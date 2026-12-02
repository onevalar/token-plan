use std::{fs, io, path::PathBuf};
use tauri::Manager;

fn marker(app: &tauri::AppHandle) -> io::Result<PathBuf> {
    let dir = app.path().app_config_dir().map_err(io::Error::other)?;
    fs::create_dir_all(&dir)?;
    Ok(dir.join("login-startup-initialized"))
}

// Only seed an absent entry once. Thereafter even deletion in the OS settings is an opt-out.
fn initialize(app: &tauri::AppHandle) -> io::Result<()> {
    let path = marker(app)?;
    if !path.try_exists()? {
        if platform::read(app)?.is_none() {
            platform::set(app, true)?;
            if platform::read(app)? != Some(true) { return Err(io::Error::other("Check startup permissions in system settings")); }
        }
        fs::write(path, b"")?;
    }
    Ok(())
}

pub fn setup(app: &tauri::AppHandle) {
    // Never register a development checkout or a preview in place of the installed app.
    let failed = (app.config().identifier == "com.onevalar.tokenplan" || cfg!(feature="store"))
        && initialize(app).inspect_err(|e| eprintln!("Login startup initialization failed: {e}")).is_err();
    app.manage(StartupWarning(std::sync::atomic::AtomicBool::new(failed)));
}

struct StartupWarning(std::sync::atomic::AtomicBool);

#[tauri::command]
pub fn launch_at_login(app: tauri::AppHandle, enabled: Option<bool>) -> Result<(bool, bool), String> {
    let warning = app.state::<StartupWarning>();
    let update = || -> io::Result<(bool, bool)> {
        if let Some(on) = enabled {
            // Record the user's choice before removing the OS entry, even after a failed first run.
            fs::write(marker(&app)?, b"")?;
            platform::set(&app, on)?;
        }
        let actual = platform::read(&app)?.unwrap_or(false);
        if enabled.is_some() { warning.0.store(false, std::sync::atomic::Ordering::Relaxed); }
        Ok((actual, warning.0.load(std::sync::atomic::Ordering::Relaxed) || enabled.is_some_and(|on| on != actual)))
    };
    update().map_err(|e| { eprintln!("Login startup setting failed: {e}"); "startup_failed".into() })
}

#[cfg(target_os="macos")]
mod platform {
    use super::*;
    use objc2_service_management::{SMAppService, SMAppServiceStatus as Status};
    pub fn read(_: &tauri::AppHandle) -> io::Result<Option<bool>> {
        // mainAppService is the containing app bundle, never the bundled data helper.
        match unsafe { SMAppService::mainAppService().status() } {
            Status::NotRegistered | Status::NotFound => Ok(None), Status::Enabled => Ok(Some(true)),
            Status::RequiresApproval => Ok(Some(false)),
            _ => Err(io::Error::other("Main app login item unavailable")),
        }
    }
    pub fn set(_: &tauri::AppHandle, on: bool) -> io::Result<()> {
        unsafe {
            let service = SMAppService::mainAppService();
            match (on, service.status()) {
                (true, Status::NotRegistered | Status::NotFound) => service.registerAndReturnError(),
                (false, Status::Enabled | Status::RequiresApproval) => service.unregisterAndReturnError(),
                _ => Ok(()),
            }.map_err(|e| io::Error::other(e.to_string()))
        }
    }
}

#[cfg(target_os="windows")]
mod platform {
    use super::*;
    use winreg::{enums::HKEY_CURRENT_USER, RegKey};
    const RUN: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
    pub fn read(app: &tauri::AppHandle) -> io::Result<Option<bool>> {
        let name = &app.package_info().name;
        let user = RegKey::predef(HKEY_CURRENT_USER);
        match user.open_subkey(RUN).and_then(|k| k.get_raw_value(name)) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e),
            Ok(_) => match user.open_subkey(r"Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run").and_then(|k| k.get_raw_value(name)) {
                Ok(v) => Ok(Some(v.bytes.first() != Some(&3))),
                Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Some(true)),
                Err(e) => Err(e),
            },
        }
    }
    pub fn set(app: &tauri::AppHandle, on: bool) -> io::Result<()> {
        let (key, _) = RegKey::predef(HKEY_CURRENT_USER).create_subkey(RUN)?;
        let name = &app.package_info().name;
        if on { key.set_value(name, &format!("\"{}\" --background", std::env::current_exe()?.display())) }
        else { match key.delete_value(name) { Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()), r => r } }
    }
}

#[cfg(target_os="linux")]
mod platform {
    use super::*;
    use gtk::glib::{KeyFile, KeyFileFlags};
    fn entry(app: &tauri::AppHandle) -> io::Result<PathBuf> {
        let dir = app.path().config_dir().map_err(io::Error::other)?;
        Ok(dir.join("autostart").join(format!("{}.desktop", app.package_info().name.to_lowercase())))
    }
    pub fn read(app: &tauri::AppHandle) -> io::Result<Option<bool>> {
        let path = entry(app)?;
        if !path.try_exists()? { return Ok(None); }
        let file = KeyFile::new();
        file.load_from_file(path, KeyFileFlags::NONE).map_err(io::Error::other)?;
        Ok(Some(!file.boolean("Desktop Entry", "Hidden").unwrap_or(false)
            && file.boolean("Desktop Entry", "X-GNOME-Autostart-enabled").unwrap_or(true)))
    }
    pub fn set(app: &tauri::AppHandle, on: bool) -> io::Result<()> {
        let path = entry(app)?;
        if !on {
            return match fs::remove_file(path) {Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()), r => r};
        }
        let exe = match app.env().appimage { Some(p) => PathBuf::from(p), None => std::env::current_exe()? };
        let exe = exe.to_str().ok_or_else(|| io::Error::other("Invalid executable path"))?;
        let quoted = exe.replace('\\', "\\\\").replace('"', "\\\"").replace('`', "\\`").replace('$', "\\$").replace('%', "%%");
        let file = KeyFile::new();
        for (key, value) in [("Type", "Application"), ("Name", &app.package_info().name), ("Exec", &format!("\"{quoted}\" --background"))] {
            file.set_string("Desktop Entry", key, value);
        }
        fs::create_dir_all(path.parent().unwrap())?;
        file.save_to_file(path).map_err(io::Error::other)
    }
}
