# macOS — system notes

Settings that can't live in a stow package: they're not files under `$HOME`, and
several have no UI at all. `bootstrap/macos.sh` re-applies them; this file says
what they are and why they exist.

Facts here are dated. Re-verify rather than trust them.

## Input source language indicator

| | |
|---|---|
| Symptom | A small capsule next to the text cursor showing the current keyboard layout. Appears when switching input source, or after idling in a text field. |
| Since | macOS Sonoma (14), with no setting in System Settings |
| Fix | `defaults write kCFPreferencesAnyApplication TSMLanguageIndicatorEnabled -bool false` |
| Apply | `killall TextInputSwitcher` — it relaunches without the indicator |
| Undo | `defaults write kCFPreferencesAnyApplication TSMLanguageIndicatorEnabled -bool true` |
| Known to reset | macOS updates, occasionally |

Drawn by `TextInputSwitcher.app`; only appears with two or more input sources
configured. There is no checkbox for it — don't go looking for one.

If it comes back after an update, run `bootstrap/macos.sh` or the two commands
above. The preference lives in `~/Library/Preferences/.GlobalPreferences.plist`.

Related but separate: if the layout changes *by itself*, that's System Settings →
Keyboard → Text Input → Input Sources → "Automatically switch to a document's
input source". Turning the indicator off only hides the symptom; that setting is
the cause.
