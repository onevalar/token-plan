//! Browser OAuth sign-in relay for Antigravity multi-account.
//! Credentials stay inside the native helper; the shell only opens Google's OAuth authorization endpoint.
use crate::{bridge, model::DesktopState};
use serde::Serialize;
use serde_json::json;
use std::process::Command;
use tauri::Manager;

const GOOGLE_OAUTH_PREFIX: &str = "https://accounts.google.com/o/oauth2/v2/auth?";

pub fn is_allowed_google_oauth_url(url: &str) -> bool {
    let Some(query) = url.strip_prefix(GOOGLE_OAUTH_PREFIX) else {
        return false;
    };
    !query.is_empty()
        && url.len() <= 2048
        && query.chars().all(|c| {
            c.is_ascii_alphanumeric()
                || matches!(c, '-' | '.' | '_' | '~' | '%' | '&' | '=' | '+' | ':' | '/')
        })
}

fn open_oauth_browser(url: &str) -> bool {
    if !is_allowed_google_oauth_url(url) {
        return false;
    }
    if option_env!("VITE_MAC_NAVIGATION_PREVIEW") == Some("1") {
        return false;
    }
    #[cfg(target_os = "macos")]
    {
        Command::new("open").arg(url).spawn().is_ok()
    }
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        Command::new("rundll32.exe")
            .args(["url.dll,FileProtocolHandler", url])
            .creation_flags(0x08000000)
            .spawn()
            .is_ok()
    }
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    {
        Command::new("xdg-open").arg(url).spawn().is_ok()
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OAuthStartReply {
    pub session_id: String,
    pub url: String,
    pub opened: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OAuthPollReply {
    pub status: String,
    pub account_id: Option<String>,
    pub error: Option<String>,
    pub state: DesktopState,
}

pub(crate) fn oauth_start_account_id(target_id: Option<String>) -> Result<String, String> {
    let account_id = target_id.unwrap_or_default();
    if !account_id.is_empty()
        && account_id != "antigravity"
        && !account_id.starts_with("antigravity@")
        && !account_id.starts_with("antigravity:")
    {
        return Err("unsupported_provider".into());
    }
    Ok(account_id)
}

#[tauri::command]
pub async fn antigravity_oauth_start(
    app: tauri::AppHandle,
    label: String,
    target_id: Option<String>,
) -> Result<OAuthStartReply, String> {
    if label.chars().count() > 120 || label.chars().any(char::is_control) {
        return Err("invalid_label".into());
    }
    let account_id = oauth_start_account_id(target_id)?;
    let bridge = app.state::<bridge::Bridge>();
    let _op = bridge.operations().lock().await;
    let (_, reply) = bridge
        .call_envelope(json!({
            "method": "oauthStart",
            "accountId": account_id,
            "value": label
        }))
        .await?;
    let url = reply["authUrl"]
        .as_str()
        .filter(|u| is_allowed_google_oauth_url(u))
        .ok_or("invalid_response")?
        .to_owned();
    let session_id = reply["sessionId"]
        .as_str()
        .filter(|s| !s.is_empty() && s.len() <= 128)
        .ok_or("invalid_response")?
        .to_owned();
    let opened = open_oauth_browser(&url);
    Ok(OAuthStartReply {
        session_id,
        url,
        opened,
    })
}

#[tauri::command]
pub async fn antigravity_oauth_reopen(url: String) -> Result<bool, String> {
    if !is_allowed_google_oauth_url(&url) {
        return Err("link_not_allowed".into());
    }
    Ok(open_oauth_browser(&url))
}

#[tauri::command]
pub async fn antigravity_oauth_poll(
    app: tauri::AppHandle,
    session_id: String,
) -> Result<OAuthPollReply, String> {
    if session_id.is_empty() || session_id.len() > 128 {
        return Err("request_failed".into());
    }
    let bridge = app.state::<bridge::Bridge>();
    let _op = bridge.operations().lock().await;
    let (state, reply) = bridge
        .call_envelope(json!({
            "method": "oauthPoll",
            "value": session_id
        }))
        .await?;
    let status = reply["oauthStatus"]
        .as_str()
        .unwrap_or("failed")
        .to_owned();
    let account_id = reply["accountId"].as_str().map(str::to_owned);
    let error = reply["oauthError"].as_str().map(str::to_owned);
    let published = if status == "completed" {
        bridge::publish_state(&app, state).await
    } else {
        state
    };
    Ok(OAuthPollReply {
        status,
        account_id,
        error,
        state: published,
    })
}

#[tauri::command]
pub async fn antigravity_oauth_cancel(
    app: tauri::AppHandle,
    session_id: String,
) -> Result<(), String> {
    if session_id.is_empty() || session_id.len() > 128 {
        return Ok(());
    }
    let bridge = app.state::<bridge::Bridge>();
    let _op = bridge.operations().lock().await;
    let _ = bridge
        .call_envelope(json!({
            "method": "oauthCancel",
            "value": session_id
        }))
        .await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{is_allowed_google_oauth_url, oauth_start_account_id};

    #[test]
    fn add_account_sends_empty_target_so_existing_primary_card_never_blocks_a_second_google_account() {
        assert_eq!(oauth_start_account_id(None).unwrap(), "");
        assert_eq!(oauth_start_account_id(Some("antigravity".into())).unwrap(), "antigravity");
        assert_eq!(oauth_start_account_id(Some("antigravity@1234abcd".into())).unwrap(), "antigravity@1234abcd");
        assert!(oauth_start_account_id(Some("claude".into())).is_err());
    }

    #[test]
    fn allows_only_google_oauth_v2_authorization_urls() {
        assert!(is_allowed_google_oauth_url(
            "https://accounts.google.com/o/oauth2/v2/auth?client_id=1071006060591-test.apps.googleusercontent.com&redirect_uri=http%3A%2F%2F127.0.0.1%3A54321%2Fauth%2Fcallback&response_type=code&scope=https%3A%2F%2Fwww.googleapis.com%2Fauth%2Fuserinfo.email&state=abc123"
        ));
        assert!(!is_allowed_google_oauth_url("https://accounts.google.com/o/oauth2/v2/auth?"));
        assert!(!is_allowed_google_oauth_url("https://evil.example/o/oauth2/v2/auth?client_id=1"));
        assert!(!is_allowed_google_oauth_url("http://accounts.google.com/o/oauth2/v2/auth?client_id=1"));
        assert!(!is_allowed_google_oauth_url("https://accounts.google.com/o/oauth2/v2/auth?state=\"bad\""));
        assert!(!is_allowed_google_oauth_url("https://accounts.google.com/o/oauth2/v2/auth?state=$(id)"));
        assert!(!is_allowed_google_oauth_url("https://accounts.google.com/o/oauth2/v2/auth?state=a b"));
    }
}
