; Stop the running desktop app (and the detached indexer, which shares the same
; executable) before the installer replaces files.
!macro NSIS_HOOK_PREINSTALL
  DetailPrint "Stopping dsearch..."
  nsExec::Exec 'taskkill /F /IM dsearch-ui.exe'
  Sleep 600
!macroend

!macro NSIS_HOOK_PREUNINSTALL
  DetailPrint "Stopping dsearch..."
  nsExec::Exec 'taskkill /F /IM dsearch-ui.exe'
  Sleep 600

  MessageBox MB_YESNO|MB_ICONQUESTION "Also delete the search index, configuration and downloaded models?$\r$\nThis cannot be undone." IDNO dsearch_keep_data
  RMDir /r "$LOCALAPPDATA\state\dsearch"
  RMDir /r "$LOCALAPPDATA\dsearch"
  RMDir /r "$APPDATA\dsearch"
  dsearch_keep_data:
!macroend
