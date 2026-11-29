// Keyboard-first navigation controller for dsearch.
// Supports `/` focus, `j`/`k` move selection, `Enter` open, `y` copy path,
// `a` stream RAG answer, `Esc` close/clear, `Ctrl+B` sidebar, `?` help sheet.

function isTypingTarget(target) {
  if (!target) return false;
  return /^(INPUT|TEXTAREA|SELECT)$/.test(target.tagName) || target.isContentEditable;
}

export function bindKeyboard(actions) {
  window.addEventListener('keydown', event => {
    const mod = event.ctrlKey || event.metaKey;
    const typing = isTypingTarget(event.target);

    if (event.key === 'Escape') {
      if (actions.isShortcutSheetOpen()) {
        event.preventDefault();
        actions.closeShortcutSheet();
        return;
      }
      if (actions.isRagOpen()) {
        event.preventDefault();
        actions.closeRag();
        return;
      }
      if (actions.isMobileSidebarOpen()) {
        event.preventDefault();
        actions.closeMobileSidebar();
        return;
      }
      if (typing) {
        event.target.blur();
      }
      if (actions.hasSearchQuery()) {
        event.preventDefault();
        actions.clearSearch();
      }
      return;
    }

    if (mod && !event.altKey && !event.shiftKey && event.code === 'KeyK') {
      event.preventDefault();
      actions.focusSearch();
      return;
    }

    if (mod && !event.altKey && !event.shiftKey && event.code === 'KeyB') {
      event.preventDefault();
      actions.toggleSidebar();
      return;
    }

    // Arrow navigation inside the search input moves result selection smoothly.
    if (event.target && event.target.id === 'searchInput') {
      if (event.key === 'ArrowDown') {
        event.preventDefault();
        actions.moveSelection(1);
        return;
      }
      if (event.key === 'ArrowUp') {
        event.preventDefault();
        actions.moveSelection(-1);
        return;
      }
    }

    if (typing || mod || event.altKey) {
      return;
    }

    switch (event.key) {
      case '/':
        event.preventDefault();
        actions.focusSearch();
        break;
      case 'j':
      case 'ArrowDown':
        if (actions.isSearchView()) {
          event.preventDefault();
          actions.moveSelection(1);
        }
        break;
      case 'k':
      case 'ArrowUp':
        if (actions.isSearchView()) {
          event.preventDefault();
          actions.moveSelection(-1);
        }
        break;
      case 'Enter':
        if (actions.isSearchView()) {
          event.preventDefault();
          actions.openSelected();
        }
        break;
      case 'y':
        if (actions.isSearchView()) {
          event.preventDefault();
          actions.copySelectedPath();
        }
        break;
      case 'a':
        event.preventDefault();
        actions.openRagFromCurrentQuery();
        break;
      case '[':
        event.preventDefault();
        actions.toggleSidebar();
        break;
      case '?':
        event.preventDefault();
        actions.toggleShortcutSheet();
        break;
      default:
        break;
    }
  });
}
