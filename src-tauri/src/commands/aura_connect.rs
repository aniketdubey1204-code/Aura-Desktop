//! Tauri IPC commands for Aura Connect (local Wi-Fi device discovery and queue handoff).

use tauri::State;

use crate::commands::state::AppState;
use crate::integrations::aura_connect::AuraConnectPeer;

#[tauri::command]
pub fn aura_connect_peers(state: State<'_, AppState>) -> Vec<AuraConnectPeer> {
    state.aura_connect.peers_list()
}

#[tauri::command]
pub async fn aura_connect_refresh(state: State<'_, AppState>) -> Result<Vec<AuraConnectPeer>, String> {
    Ok(state.aura_connect.refresh_discovery().await)
}

#[tauri::command]
pub async fn aura_connect_handoff_to_peer(
    state: State<'_, AppState>,
    peer_id: String,
) -> Result<bool, String> {
    state.aura_connect.handoff_to_peer(&peer_id).await
}

#[tauri::command]
pub async fn aura_connect_pull_from_peer(
    state: State<'_, AppState>,
    peer_id: String,
) -> Result<bool, String> {
    state.aura_connect.pull_from_peer(&peer_id).await
}
