//! Windows implementation of [`DesktopEnvironment`].
//!
//! There is no cliphist/Hyprland equivalent here, so the adapter uses the
//! built-in Windows clipboard through PowerShell. Each operation is a single
//! short-lived `powershell.exe` call; OCR runs are user-initiated and rare, so
//! the process startup cost is irrelevant and it avoids pulling in extra Win32
//! clipboard/UI dependencies.

use crate::error::{DsearchError, Result};
use crate::ports::desktop::DesktopEnvironment;
use std::io::Write;
use std::path::Path;
use std::process::{Command, Stdio};
use std::thread;
use std::time::Duration;

pub struct WindowsDesktop;

impl WindowsDesktop {
    fn powershell(script: &str, env: &[(&str, &str)], stdin: Option<&[u8]>) -> Result<bool> {
        let mut command = Command::new("powershell.exe");
        command
            .args([
                "-NoProfile",
                "-NonInteractive",
                "-ExecutionPolicy",
                "Bypass",
                "-Command",
            ])
            .arg(script)
            .stdout(Stdio::null())
            .stderr(Stdio::piped());
        for (key, value) in env {
            command.env(key, value);
        }
        if stdin.is_some() {
            command.stdin(Stdio::piped());
        } else {
            command.stdin(Stdio::null());
        }

        let mut child = command.spawn().map_err(|error| {
            DsearchError::ExternalTool(format!("cannot launch powershell.exe: {error}"))
        })?;
        if let Some(bytes) = stdin {
            if let Some(mut pipe) = child.stdin.take() {
                pipe.write_all(bytes)?;
            }
        }
        let output = child.wait_with_output()?;
        Ok(output.status.success())
    }
}

const READ_CLIPBOARD_IMAGE: &str = r#"
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$image = [System.Windows.Forms.Clipboard]::GetImage()
if ($null -eq $image) { exit 3 }
$image.Save($env:DSEARCH_OCR_TARGET, [System.Drawing.Imaging.ImageFormat]::Png)
"#;

const NOTIFY_SCRIPT: &str = r#"
Add-Type -AssemblyName System.Windows.Forms
$icon = New-Object System.Windows.Forms.NotifyIcon
$icon.Icon = [System.Drawing.SystemIcons]::Information
$icon.Visible = $true
$icon.ShowBalloonTip(4000, $env:DSEARCH_NOTIFY_TITLE, $env:DSEARCH_NOTIFY_BODY, [System.Windows.Forms.ToolTipIcon]::Info)
Start-Sleep -Milliseconds 4500
$icon.Dispose()
"#;

const FOCUS_AND_PASTE_BY_HWND: &str = r#"
Add-Type -AssemblyName System.Windows.Forms
Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class DsearchFocus {
    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);
}
"@
[DsearchFocus]::SetForegroundWindow([IntPtr]$env:DSEARCH_WINDOW) | Out-Null
Start-Sleep -Milliseconds 150
[System.Windows.Forms.SendKeys]::SendWait('^v')
"#;

const FOCUS_AND_PASTE_BY_TITLE: &str = r#"
Add-Type -AssemblyName System.Windows.Forms
$shell = New-Object -ComObject WScript.Shell
$shell.AppActivate($env:DSEARCH_WINDOW) | Out-Null
Start-Sleep -Milliseconds 150
[System.Windows.Forms.SendKeys]::SendWait('^v')
"#;

impl DesktopEnvironment for WindowsDesktop {
    fn decode_clipboard_image(&self, clip_id: &str, dest_path: &Path) -> Result<()> {
        // A real path is the simplest way to feed an existing screenshot into
        // the OCR pipeline; otherwise read the current clipboard image.
        let candidate = Path::new(clip_id);
        if !clip_id.trim().is_empty() && candidate.is_file() {
            std::fs::copy(candidate, dest_path)?;
            return Ok(());
        }

        let target = dest_path.to_string_lossy().to_string();
        let ok = Self::powershell(
            READ_CLIPBOARD_IMAGE,
            &[("DSEARCH_OCR_TARGET", &target)],
            None,
        )?;
        if !ok || !dest_path.is_file() {
            return Err(DsearchError::ExternalTool(
                "no image found on the Windows clipboard".into(),
            ));
        }
        Ok(())
    }

    fn copy_text_to_clipboard(&self, text: &str) -> Result<()> {
        // `clip.exe` mangles non-ANSI text in some locales, so route the bytes
        // through Set-Clipboard, which handles Unicode correctly.
        let script = r#"
$text = [Console]::In.ReadToEnd()
Set-Clipboard -Value $text
"#;
        let ok = Self::powershell(script, &[], Some(text.as_bytes()))?;
        if !ok {
            return Err(DsearchError::ExternalTool("Set-Clipboard failed".into()));
        }
        Ok(())
    }

    fn focus_and_paste(&self, window_addr: &str) -> Result<()> {
        let window = window_addr.trim();
        if window.is_empty() {
            return Ok(());
        }
        let (script, env) = if window.chars().all(|c| c.is_ascii_digit()) {
            (FOCUS_AND_PASTE_BY_HWND, vec![("DSEARCH_WINDOW", window)])
        } else {
            (FOCUS_AND_PASTE_BY_TITLE, vec![("DSEARCH_WINDOW", window)])
        };
        if !Self::powershell(script, &env, None)? {
            return Err(DsearchError::ExternalTool(
                "could not focus the target window for paste".into(),
            ));
        }
        thread::sleep(Duration::from_millis(50));
        Ok(())
    }

    fn notify(&self, title: &str, body: &str, _urgency: &str) {
        // Windows has no urgency levels for balloon tips; all notifications are
        // shown the same way. Failures are intentionally ignored: notifications
        // must never break the OCR result.
        let _ = Self::powershell(
            NOTIFY_SCRIPT,
            &[
                ("DSEARCH_NOTIFY_TITLE", title),
                ("DSEARCH_NOTIFY_BODY", body),
            ],
            None,
        );
    }
}
