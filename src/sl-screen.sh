# sl-screen.sh - Terminal screen capture and analysis library
#
# Provides functions for capturing terminal screen content,
# analyzing text positions, and calculating display widths.
# Requires $bindir to be set for Perl library path.

##############################################################################
# Terminal utilities
##############################################################################

NBSP=$'\xc2\xa0'  # U+00A0 Non-Breaking Space

# Set TERM_LINES and TERM_COLS from the terminal
get_terminal_size() {
    if size=$(stty size </dev/tty 2>/dev/null); then
        TERM_LINES=${size%% *}
        TERM_COLS=${size##* }
    else
        TERM_LINES=$(tput lines 2>/dev/null || echo "${LINES:-24}")
        TERM_COLS=$(tput cols 2>/dev/null || echo "${COLUMNS:-80}")
    fi
}


# Move cursor to (row, col) and print.
# Usage: mvprintf ROW COL FORMAT [ARGS...]
mvprintf() {
    local row=$1 col=$2
    shift 2
    printf "\033[%d;%dH" "$row" "$col"
    # shellcheck disable=SC2059
    printf "$@"
}

##############################################################################
# Screen capture backends
#
# Each backend function outputs the screen text to stdout.
# To add a new backend:
#   1. Define capture_screen__<name>()
#   2. Add detection logic to capture_screen_text()
##############################################################################

capture_screen__iterm() {
    osascript <<'APPLESCRIPT' 2>/dev/null
tell application "iTerm2"
  if not (exists current window) then return ""
  set s to current session of current tab of current window
  try
    return contents of s
  on error
    return text of s
  end try
end tell
APPLESCRIPT
}

capture_screen__apple_terminal() {
    osascript <<'APPLESCRIPT' 2>/dev/null
tell application "Terminal"
  if not (exists front window) then return ""
  return contents of selected tab of front window
end tell
APPLESCRIPT
}

capture_screen__ghostty() {
    # write_screen_file captures the entire window, not individual panes,
    # so bail out when splits are present.
    local saved_cb filepath
    saved_cb=$(pbpaste 2>/dev/null)
    osascript <<'APPLESCRIPT' 2>/dev/null || return 1
tell application "Ghostty"
  if (count of terminals of selected tab of front window) > 1 then
    error "splits not supported"
  end if
  perform action "write_screen_file:copy" on focused terminal of selected tab of front window
end tell
APPLESCRIPT
    filepath=$(pbpaste 2>/dev/null)
    # Restore clipboard
    if [[ -n "$saved_cb" ]]; then
        printf '%s' "$saved_cb" | pbcopy 2>/dev/null
    fi
    [[ -f "$filepath" ]] || return 1
    printf '%s' "$(<"$filepath")"
    rm -f "$filepath"
}

capture_screen__cmux() {
    cmux read-screen 2>/dev/null
}

# herdr drops blank lines at the bottom, including the one with NBSP
# printed by get_visible_screen, so restore them up to TERM_LINES.
capture_screen__herdr() {
    local text
    text=$("${HERDR_BIN_PATH:-herdr}" pane read "$HERDR_PANE_ID" \
        --source visible --format text 2>/dev/null) || return 1
    printf '%s\n' "$text" | awk -v lines="$TERM_LINES" -v last="$NBSP" '
        { print }
        END { while (++NR < lines) print ""; if (NR == lines) print last }
    '
}

# Requires remote control to be enabled in kitty.conf (see README.md)
capture_screen__kitty() {
    kitten @ get-text --match "id:$KITTY_WINDOW_ID" --extent=screen 2>/dev/null
}

# Dispatch to the appropriate backend, mostly based on TERM_PROGRAM
capture_screen_text() {
    # cmux embeds Ghostty and reports TERM_PROGRAM=ghostty, but AppleScript
    # would reach Ghostty.app, a separate process.  Its own CLI reads the
    # surface directly, so no AppleScript, no clipboard, and splits work.
    if [[ -n ${CMUX_SURFACE_ID:-} ]] && command -v cmux > /dev/null; then
        capture_screen__cmux
        return
    fi
    # kitty does not set TERM_PROGRAM.  Check TERM as well, because
    # KITTY_WINDOW_ID is inherited by multiplexers running inside kitty.
    if [[ ${TERM:-} == xterm-kitty && -n ${KITTY_WINDOW_ID:-} ]]; then
        capture_screen__kitty
        return
    fi
    case "${TERM_PROGRAM:-}" in
        iTerm.app)      capture_screen__iterm ;;
        Apple_Terminal) capture_screen__apple_terminal ;;
        ghostty)        capture_screen__ghostty ;;
        herdr)          capture_screen__herdr ;;
        *)              return 1 ;;
    esac
}

##############################################################################
# Screen text retrieval and analysis
##############################################################################

# Normalize captured screen text: convert \r to \n and strip trailing spaces
normalize_screen_text() {
    local s=$1
    s=${s//$'\r'/$'\n'}
    printf '%s' "$s" | sed 's/  *$//'
}

# Get the visible portion of the captured screen text.
# Output is normalized (trailing spaces stripped).
get_visible_screen() {
    get_terminal_size
    # Write NBSP (U+00A0) at the screen bottom to ensure the terminal
    # buffer extends to TERM_LINES.  Without a visible character,
    # AppleScript "contents" may omit trailing empty lines, causing
    # tail to pick up scrollback data after clear.
    # NBSP is stripped by normalize_screen_text and does not affect
    # sweep calculations.  The last line is outside the SL area.
    mvprintf "$TERM_LINES" 1 '%s\b' "$NBSP" > /dev/tty
    local screen
    screen=$(capture_screen_text) || return 1
    screen=$(normalize_screen_text "$screen")
    printf '%s\n' "$screen" | tail -n "$TERM_LINES"
}

# Calculate the maximum display width across input lines.
# Handles multibyte and wide characters correctly via Text::VisualWidth::PP.
# Reads from stdin, prints the max display width.
calc_max_display_col() {
    PERL_BADLANG=0 perl -Mlib="$bindir/perl5/lib/perl5" -CSD -MText::VisualWidth::PP=vwidth -e '
        my $m = -1;
        while (<STDIN>) {
            chomp;
            s/ +$//;
            my $w = vwidth($_);
            $m = $w if $w > $m;
        }
        print $m;
    '
}
