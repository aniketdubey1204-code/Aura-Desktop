//! Local-Wi-Fi continuity and queue handoff service between Aura Desktop and Aura Mobile.
//!
//! Discovers peers over UDP (`8766`), serves live state + queue over HTTP (`8765`),
//! and supports bidirectional mid-song queue + position handoff matching
//! `AuraConnectManager.kt` on Android.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use axum::extract::State as AxumState;
use axum::http::{header, HeaderMap, HeaderValue, Method, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::Router;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::net::UdpSocket;

use crate::audio::playback_service::PlaybackService;
use crate::models::stream_models::PlayableTrack;

pub const CONNECT_HTTP_PORT: u16 = 8765;
pub const CONNECT_UDP_PORT: u16 = 8766;
const MAX_HANDOFF_QUEUE_ITEMS: usize = 100;
const PEER_STALE_MS: u64 = 15_000;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AuraConnectPeer {
    pub id: String,
    pub name: String,
    #[serde(rename = "type")]
    pub peer_type: String,
    pub output_route: String,
    pub ip: String,
    pub port: u16,
    pub is_playing: bool,
    pub current_track_title: Option<String>,
    pub current_track_artist: Option<String>,
    pub last_seen_ms: u64,
}

#[derive(Clone)]
struct ServerState {
    service: Arc<AuraConnectService>,
}

pub struct AuraConnectService {
    playback: Arc<PlaybackService>,
    http: reqwest::Client,
    device_id: String,
    device_name: String,
    peers: Mutex<HashMap<String, AuraConnectPeer>>,
    udp_socket: Mutex<Option<Arc<UdpSocket>>>,
}

impl AuraConnectService {
    pub fn new(playback: Arc<PlaybackService>, http: reqwest::Client) -> Self {
        let host = std::env::var("COMPUTERNAME")
            .or_else(|_| std::env::var("HOSTNAME"))
            .unwrap_or_else(|_| "Aura Desktop".to_string());
        let clean_name = host.trim().to_string();
        let slug: String = clean_name
            .to_lowercase()
            .chars()
            .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
            .collect();
        let device_id = format!("desktop-{}", slug.trim_matches('-'));

        Self {
            playback,
            http,
            device_id,
            device_name: if clean_name.is_empty() {
                "Aura Desktop".to_string()
            } else {
                clean_name
            },
            peers: Mutex::new(HashMap::new()),
            udp_socket: Mutex::new(None),
        }
    }

    pub fn start(self: &Arc<Self>) {
        // 1. HTTP Server on 0.0.0.0:8765
        let http_svc = Arc::clone(self);
        tauri::async_runtime::spawn(async move {
            let state = ServerState { service: http_svc };
            let app = Router::new()
                .route("/aura-connect/state", get(http_get_state).options(http_options))
                .route(
                    "/aura-connect/action",
                    post(http_post_action).get(http_get_action).options(http_options),
                )
                .with_state(state);

            match tokio::net::TcpListener::bind(("0.0.0.0", CONNECT_HTTP_PORT)).await {
                Ok(listener) => {
                    if let Err(e) = axum::serve(listener, app).await {
                        eprintln!("AuraConnect HTTP server error: {e}");
                    }
                }
                Err(e) => {
                    eprintln!("AuraConnect failed to bind HTTP {CONNECT_HTTP_PORT}: {e}");
                }
            }
        });

        // 2. UDP Listener + Heartbeat on 0.0.0.0:8766
        let udp_svc = Arc::clone(self);
        tauri::async_runtime::spawn(async move {
            let sock = match UdpSocket::bind(("0.0.0.0", CONNECT_UDP_PORT)).await {
                Ok(s) => {
                    let _ = s.set_broadcast(true);
                    Arc::new(s)
                }
                Err(e) => {
                    eprintln!("AuraConnect failed to bind UDP {CONNECT_UDP_PORT}: {e}");
                    return;
                }
            };

            if let Ok(mut guard) = udp_svc.udp_socket.lock() {
                *guard = Some(Arc::clone(&sock));
            }

            // Spawn periodic presence broadcast loop (every 4s)
            let hb_sock = Arc::clone(&sock);
            let hb_svc = Arc::clone(&udp_svc);
            tauri::async_runtime::spawn(async move {
                loop {
                    let payload = hb_svc.build_presence_json().to_string();
                    let _ = hb_sock
                        .send_to(payload.as_bytes(), ("255.255.255.255", CONNECT_UDP_PORT))
                        .await;
                    hb_svc.prune_stale_peers();
                    tokio::time::sleep(Duration::from_secs(4)).await;
                }
            });

            // Initial discovery broadcast
            let _ = udp_svc.send_discover_broadcast().await;

            // Receive loop
            let mut buf = vec![0u8; 8192];
            loop {
                match sock.recv_from(&mut buf).await {
                    Ok((len, addr)) => {
                        let text = String::from_utf8_lossy(&buf[..len]).trim().to_string();
                        if !text.starts_with('{') {
                            continue;
                        }
                        let Ok(val) = serde_json::from_str::<Value>(&text) else {
                            continue;
                        };
                        let msg_type = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
                        if msg_type == "aura_discover" || text.contains("aura_ping") {
                            let sender_id = val.get("deviceId").and_then(|v| v.as_str()).unwrap_or("");
                            if sender_id == udp_svc.device_id {
                                continue;
                            }
                            let reply = udp_svc.build_state_json(false).to_string();
                            let _ = sock.send_to(reply.as_bytes(), addr).await;
                        } else if msg_type == "aura_presence" || msg_type == "aura_state" {
                            udp_svc.handle_peer_beacon(&val, addr.ip().to_string());
                        }
                    }
                    Err(e) => {
                        eprintln!("AuraConnect UDP recv error: {e}");
                        tokio::time::sleep(Duration::from_millis(500)).await;
                    }
                }
            }
        });
    }

    pub fn peers_list(&self) -> Vec<AuraConnectPeer> {
        self.prune_stale_peers();
        let guard = self.peers.lock().unwrap_or_else(|e| e.into_inner());
        let mut list: Vec<AuraConnectPeer> = guard.values().cloned().collect();
        list.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
        list
    }

    pub async fn refresh_discovery(&self) -> Vec<AuraConnectPeer> {
        let _ = self.send_discover_broadcast().await;
        self.prune_stale_peers();
        self.peers_list()
    }

    async fn send_discover_broadcast(&self) -> Result<(), String> {
        let sock = {
            let guard = self.udp_socket.lock().unwrap_or_else(|e| e.into_inner());
            guard.clone()
        };
        let Some(sock) = sock else {
            return Ok(());
        };
        let discover = json!({
            "type": "aura_discover",
            "deviceId": self.device_id,
            "deviceName": self.device_name,
            "deviceType": "desktop",
            "httpPort": CONNECT_HTTP_PORT,
        })
        .to_string();
        let addr: SocketAddr = format!("255.255.255.255:{CONNECT_UDP_PORT}")
            .parse()
            .map_err(|e| format!("{e}"))?;
        sock.send_to(discover.as_bytes(), addr)
            .await
            .map(|_| ())
            .map_err(|e| format!("UDP broadcast failed: {e}"))
    }

    pub async fn handoff_to_peer(&self, peer_id: &str) -> Result<bool, String> {
        let peer = {
            let guard = self.peers.lock().unwrap_or_else(|e| e.into_inner());
            guard.get(peer_id).cloned()
        }
        .ok_or_else(|| "Device not found".to_string())?;

        let snap = self.playback.snapshot();
        let raw_queue: Vec<PlayableTrack> = if !snap.queue.is_empty() {
            snap.queue
        } else {
            snap.current.into_iter().collect()
        };
        if raw_queue.is_empty() {
            return Err("Nothing is currently playing".to_string());
        }

        let current_idx = snap.current_index.max(0) as usize;
        let (windowed, rel_idx) = slice_queue_window(&raw_queue, current_idx);
        let tracks_json: Vec<Value> = windowed.iter().map(encode_track_json).collect();

        let payload = json!({
            "action": "handoff_queue",
            "currentIndex": rel_idx,
            "positionMs": snap.position_ms,
            "isPlaying": snap.is_playing,
            "sourceLabel": format!("Handoff from {}", self.device_name),
            "tracks": tracks_json,
        });

        let url = format!("http://{}:{}/aura-connect/action", peer.ip, peer.port);
        let resp = self
            .http
            .post(&url)
            .timeout(Duration::from_secs(5))
            .json(&payload)
            .send()
            .await
            .map_err(|e| format!("Failed to reach {}: {e}", peer.name))?;

        if !resp.status().is_success() {
            return Err(format!("{} returned HTTP {}", peer.name, resp.status()));
        }

        self.playback.pause().await;
        Ok(true)
    }

    pub async fn pull_from_peer(&self, peer_id: &str) -> Result<bool, String> {
        let peer = {
            let guard = self.peers.lock().unwrap_or_else(|e| e.into_inner());
            guard.get(peer_id).cloned()
        }
        .ok_or_else(|| "Device not found".to_string())?;

        let state_url = format!("http://{}:{}/aura-connect/state", peer.ip, peer.port);
        let resp = self
            .http
            .get(&state_url)
            .timeout(Duration::from_secs(4))
            .send()
            .await
            .map_err(|e| format!("Failed to reach {}: {e}", peer.name))?;

        if !resp.status().is_success() {
            return Err(format!("{} returned HTTP {}", peer.name, resp.status()));
        }

        let state_json: Value = resp
            .json()
            .await
            .map_err(|e| format!("Invalid response from {}: {e}", peer.name))?;

        let Some(playback) = state_json.get("playback") else {
            return Ok(false);
        };

        let mut tracks: Vec<PlayableTrack> = playback
            .get("queue")
            .and_then(|q| q.as_array())
            .map(|arr| arr.iter().filter_map(decode_track_json).collect())
            .unwrap_or_default();

        if tracks.is_empty() {
            if let Some(single) = playback.get("track").and_then(decode_track_json) {
                tracks.push(single);
            }
        }
        if tracks.is_empty() {
            return Err(format!("{} has no active track to pull", peer.name));
        }

        let start_idx = playback
            .get("currentIndex")
            .and_then(|v| v.as_u64())
            .unwrap_or(0) as usize;
        let clamped_idx = start_idx.min(tracks.len().saturating_sub(1));
        let pos_ms = playback.get("positionMs").and_then(|v| v.as_u64()).unwrap_or(0);
        let is_playing = playback
            .get("isPlaying")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);

        self.apply_handoff(
            tracks,
            clamped_idx,
            pos_ms,
            is_playing,
            &format!("Handoff from {}", peer.name),
        )
        .await;

        let action_url = format!("http://{}:{}/aura-connect/action", peer.ip, peer.port);
        let _ = self
            .http
            .post(&action_url)
            .timeout(Duration::from_secs(3))
            .json(&json!({ "action": "pause" }))
            .send()
            .await;

        Ok(true)
    }

    async fn apply_handoff(
        &self,
        tracks: Vec<PlayableTrack>,
        start_index: usize,
        position_ms: u64,
        auto_play: bool,
        source_label: &str,
    ) {
        if tracks.is_empty() {
            return;
        }
        self.playback
            .play_queue(tracks, start_index, source_label, false, false)
            .await;
        if position_ms > 0 {
            // Give the player a brief moment to load the stream before seeking.
            let pb = Arc::clone(&self.playback);
            tauri::async_runtime::spawn(async move {
                tokio::time::sleep(Duration::from_millis(650)).await;
                pb.seek(Duration::from_millis(position_ms)).await;
                if !auto_play {
                    pb.pause().await;
                }
            });
        } else if !auto_play {
            self.playback.pause().await;
        }
    }

    fn build_presence_json(&self) -> Value {
        let snap = self.playback.snapshot();
        json!({
            "type": "aura_presence",
            "device": {
                "id": self.device_id,
                "name": self.device_name,
                "type": "desktop",
                "outputRoute": "Desktop",
                "httpPort": CONNECT_HTTP_PORT,
            },
            "playback": {
                "isPlaying": snap.is_playing,
                "track": snap.current.as_ref().map(encode_track_json),
            }
        })
    }

    fn build_state_json(&self, include_queue: bool) -> Value {
        let snap = self.playback.snapshot();
        let current_idx = snap.current_index.max(0) as usize;
        let mut playback_obj = json!({
            "isPlaying": snap.is_playing,
            "positionMs": snap.position_ms,
            "durationMs": snap.duration_ms,
            "currentIndex": current_idx,
            "track": snap.current.as_ref().map(encode_track_json),
        });

        if include_queue {
            let (windowed, rel_idx) = slice_queue_window(&snap.queue, current_idx);
            let queue_json: Vec<Value> = windowed.iter().map(encode_track_json).collect();
            if let Some(map) = playback_obj.as_object_mut() {
                map.insert("currentIndex".to_string(), json!(rel_idx));
                map.insert("queue".to_string(), json!(queue_json));
            }
        }

        json!({
            "type": "aura_state",
            "device": {
                "id": self.device_id,
                "name": self.device_name,
                "type": "desktop",
                "outputRoute": "Desktop",
                "httpPort": CONNECT_HTTP_PORT,
            },
            "playback": playback_obj,
        })
    }

    fn handle_peer_beacon(&self, val: &Value, sender_ip: String) {
        let dev = val.get("device");
        let peer_id = dev
            .and_then(|d| d.get("id"))
            .and_then(|v| v.as_str())
            .or_else(|| val.get("deviceId").and_then(|v| v.as_str()))
            .map(str::trim)
            .filter(|s| !s.is_empty());

        let Some(peer_id) = peer_id else {
            return;
        };
        if peer_id == self.device_id {
            return;
        }

        let peer_name = dev
            .and_then(|d| d.get("name"))
            .and_then(|v| v.as_str())
            .or_else(|| val.get("deviceName").and_then(|v| v.as_str()))
            .filter(|s| !s.trim().is_empty())
            .unwrap_or("Aura Device")
            .to_string();

        let peer_type = dev
            .and_then(|d| d.get("type"))
            .and_then(|v| v.as_str())
            .or_else(|| val.get("deviceType").and_then(|v| v.as_str()))
            .filter(|s| !s.trim().is_empty())
            .unwrap_or("phone")
            .to_string();

        let output_route = dev
            .and_then(|d| d.get("outputRoute"))
            .and_then(|v| v.as_str())
            .or_else(|| val.get("outputRoute").and_then(|v| v.as_str()))
            .filter(|s| !s.trim().is_empty())
            .unwrap_or("Phone Speaker")
            .to_string();

        let port = dev
            .and_then(|d| d.get("httpPort"))
            .and_then(|v| v.as_u64())
            .or_else(|| val.get("httpPort").and_then(|v| v.as_u64()))
            .unwrap_or(CONNECT_HTTP_PORT as u64) as u16;

        let playback = val.get("playback");
        let is_playing = playback
            .and_then(|p| p.get("isPlaying"))
            .and_then(|v| v.as_bool())
            .or_else(|| val.get("isPlaying").and_then(|v| v.as_bool()))
            .unwrap_or(false);

        let track = playback.and_then(|p| p.get("track"));
        let current_track_title = track
            .and_then(|t| t.get("title"))
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .map(ToString::to_string);
        let current_track_artist = track
            .and_then(|t| t.get("artist"))
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .map(ToString::to_string);

        let peer = AuraConnectPeer {
            id: peer_id.to_string(),
            name: peer_name,
            peer_type,
            output_route,
            ip: sender_ip,
            port,
            is_playing,
            current_track_title,
            current_track_artist,
            last_seen_ms: now_ms(),
        };

        if let Ok(mut guard) = self.peers.lock() {
            guard.insert(peer.id.clone(), peer);
        }
    }

    fn prune_stale_peers(&self) {
        let now = now_ms();
        if let Ok(mut guard) = self.peers.lock() {
            guard.retain(|_, p| now.saturating_sub(p.last_seen_ms) <= PEER_STALE_MS);
        }
    }
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn slice_queue_window(queue: &[PlayableTrack], current_index: usize) -> (Vec<PlayableTrack>, usize) {
    if queue.is_empty() {
        return (Vec::new(), 0);
    }
    let clamped = current_index.min(queue.len() - 1);
    if queue.len() <= MAX_HANDOFF_QUEUE_ITEMS {
        return (queue.to_vec(), clamped);
    }
    let half = MAX_HANDOFF_QUEUE_ITEMS / 2;
    let start = clamped.saturating_sub(half).min(queue.len() - MAX_HANDOFF_QUEUE_ITEMS);
    let end = (start + MAX_HANDOFF_QUEUE_ITEMS).min(queue.len());
    (queue[start..end].to_vec(), clamped - start)
}

fn encode_track_json(track: &PlayableTrack) -> Value {
    json!({
        "title": track.title,
        "artist": track.artist,
        "album": track.album,
        "artworkUrl": track.artwork_url,
        "videoId": track.video_id,
        "durationMs": track.duration_ms.max(0),
    })
}

fn decode_track_json(val: &Value) -> Option<PlayableTrack> {
    let title = val.get("title")?.as_str()?.trim().to_string();
    if title.is_empty() {
        return None;
    }
    let artist = val
        .get("artist")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("Unknown")
        .to_string();
    let album = val
        .get("album")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("")
        .to_string();
    let artwork_url = val
        .get("artworkUrl")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("")
        .to_string();
    let video_id = val
        .get("videoId")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("")
        .to_string();
    let duration_ms = val
        .get("durationMs")
        .and_then(|v| v.as_i64())
        .unwrap_or(0)
        .max(0);

    Some(PlayableTrack {
        title,
        artist,
        album,
        artwork_url,
        video_id,
        duration_ms,
        ..Default::default()
    })
}

fn cors_response(status: StatusCode, body: String) -> Response {
    let mut headers = HeaderMap::new();
    headers.insert(header::CONTENT_TYPE, HeaderValue::from_static("application/json"));
    headers.insert(header::ACCESS_CONTROL_ALLOW_ORIGIN, HeaderValue::from_static("*"));
    headers.insert(
        header::ACCESS_CONTROL_ALLOW_METHODS,
        HeaderValue::from_static("GET, POST, OPTIONS"),
    );
    headers.insert(
        header::ACCESS_CONTROL_ALLOW_HEADERS,
        HeaderValue::from_static("Content-Type"),
    );
    (status, headers, body).into_response()
}

async fn http_options() -> Response {
    cors_response(StatusCode::NO_CONTENT, String::new())
}

async fn http_get_state(AxumState(state): AxumState<ServerState>) -> Response {
    let body = state.service.build_state_json(true).to_string();
    cors_response(StatusCode::OK, body)
}

async fn http_get_action(AxumState(state): AxumState<ServerState>) -> Response {
    let body = state.service.build_state_json(false).to_string();
    cors_response(StatusCode::OK, body)
}

async fn http_post_action(
    AxumState(state): AxumState<ServerState>,
    method: Method,
    body: String,
) -> Response {
    if method != Method::POST {
        return cors_response(StatusCode::METHOD_NOT_ALLOWED, r#"{"error":"Method not allowed"}"#.to_string());
    }
    let Ok(val) = serde_json::from_str::<Value>(&body) else {
        return cors_response(StatusCode::BAD_REQUEST, r#"{"error":"Invalid JSON"}"#.to_string());
    };
    let action = val.get("action").and_then(|v| v.as_str()).unwrap_or("");
    match action {
        "pause" => state.service.playback.pause().await,
        "play" => state.service.playback.play_resume().await,
        "toggle" => state.service.playback.toggle().await,
        "next" => state.service.playback.next().await,
        "previous" => state.service.playback.previous().await,
        "seek" => {
            if let Some(pos_ms) = val.get("positionMs").and_then(|v| v.as_u64()) {
                state
                    .service
                    .playback
                    .seek(Duration::from_millis(pos_ms))
                    .await;
            }
        }
        "handoff_queue" => {
            let tracks: Vec<PlayableTrack> = val
                .get("tracks")
                .and_then(|v| v.as_array())
                .map(|arr| arr.iter().filter_map(decode_track_json).collect())
                .unwrap_or_default();
            if !tracks.is_empty() {
                let start_idx = val
                    .get("currentIndex")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0) as usize;
                let clamped = start_idx.min(tracks.len().saturating_sub(1));
                let pos_ms = val.get("positionMs").and_then(|v| v.as_u64()).unwrap_or(0);
                let is_playing = val.get("isPlaying").and_then(|v| v.as_bool()).unwrap_or(true);
                let source_label = val
                    .get("sourceLabel")
                    .and_then(|v| v.as_str())
                    .unwrap_or("Handoff from Aura");
                state
                    .service
                    .apply_handoff(tracks, clamped, pos_ms, is_playing, source_label)
                    .await;
            }
        }
        _ => {
            return cors_response(StatusCode::BAD_REQUEST, r#"{"error":"Unknown action"}"#.to_string());
        }
    }
    cors_response(StatusCode::OK, r#"{"ok":true}"#.to_string())
}
