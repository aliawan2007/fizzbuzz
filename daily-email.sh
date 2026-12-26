#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
LOGS_DIR="$PROJECT_DIR/logs"
TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
LOG_FILE="$LOGS_DIR/daily-email_${TIMESTAMP}.log"

# Ensure logs directory exists
mkdir -p "$LOGS_DIR"

# ── Logging ──────────────────────────────────────────────────────────────────
# Everything the user sees in the console is also copied to the log file.
log() {
  local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  echo "$msg" | tee -a "$LOG_FILE"
}

# Run a command, streaming stdout+stderr to both console and log
run() {
  log ">>> $*"
  "$@" 2>&1 | tee -a "$LOG_FILE"
  local rc=${PIPESTATUS[0]}
  if [ $rc -ne 0 ]; then
    log "ERROR: command exited with code $rc"
    return $rc
  fi
}

# Prompt the user for yes/no (default no)
ask_yn() {
  local prompt="$1"
  local answer
  while true; do
    echo -n "$prompt [y/N]: " | tee -a "$LOG_FILE"
    read -r answer
    echo "$answer" >> "$LOG_FILE"
    case "$answer" in
      [Yy]|[Yy][Ee][Ss]) return 0 ;;
      [Nn]|[Nn][Oo]|"") return 1 ;;
      *) echo "Please answer y or n." ;;
    esac
  done
}

# ── Environment ──────────────────────────────────────────────────────────────
# Load .env if present (simple KEY=VALUE, no quoting tricks)
if [ -f "$PROJECT_DIR/.env" ]; then
  set -a
  # shellcheck disable=SC1091
  source "$PROJECT_DIR/.env"
  set +a
fi

TEST_EMAIL_RECIPIENT="${TEST_EMAIL_RECIPIENT:-}"

# ── CLI ──────────────────────────────────────────────────────────────────────
MODE="interactive"
case "${1:-}" in
  --auto) MODE="auto" ;;
  --help|-h)
    echo "Usage: $0 [--auto]"
    echo "  (no flag)   Interactive mode: prompts for choices and confirmations"
    echo "  --auto      Unattended mode: no prompts, for cron / GitHub Actions"
    exit 0
    ;;
  "") ;;
  *)
    echo "Unknown argument: $1" >&2
    echo "Usage: $0 [--auto]" >&2
    exit 2
    ;;
esac

# ══════════════════════════════════════════════════════════════════════════════
# INTERACTIVE MODE
# ══════════════════════════════════════════════════════════════════════════════
interactive_mode() {
  log "=== FizzBuzz Daily Email — Interactive Mode ==="
  log "Project: $PROJECT_DIR"

  # Step 1: Scrape
  log "STEP 1/5: Scraping Fizz..."
  echo ""
  echo "  Which feed do you want to scrape?"
  echo "    1) For You (personalized)"
  echo "    2) Top — This Week (default)"
  echo "    3) Top — Today"
  echo "    4) Top — This Month"
  echo "    5) Top — All Time"
  echo "    6) New (chronological)"
  echo ""
  local feed_choice feed_arg
  echo -n "  Choice [1-6, default 2]: "
  read -r feed_choice
  feed_choice="${feed_choice:-2}"
  case "$feed_choice" in
    1) feed_arg="for_you" ;;
    2) feed_arg="home_top_week" ;;
    3) feed_arg="home_top_day" ;;
    4) feed_arg="home_top_month" ;;
    5) feed_arg="home_top_all" ;;
    6) feed_arg="new" ;;
    *)
      log "Invalid choice '$feed_choice', defaulting to Top — This Week."
      feed_arg="home_top_week"
      ;;
  esac
  log "Scraping feed: $feed_arg"
  cd "$PROJECT_DIR/scraping"
  run node top-feed.mjs --feed "$feed_arg"

  # Step 2: Sanitize
  log "STEP 2/5: Sanitizing data..."
  cd "$PROJECT_DIR/email"
  run python3 sanitize.py

  # Step 3: Generate raw email
  log "STEP 3/5: Generating email content..."
  run python3 generate-email.py

  # Step 4: Assemble
  log "STEP 4/5: Assembling email..."
  local latest_raw
  latest_raw=$(ls -t "$PROJECT_DIR"/email/output/fizz_raw_*.html 2>/dev/null | head -1 || true)
  if [ -z "$latest_raw" ]; then
    log "ERROR: No fizz_raw_*.html found in email/output/"
    exit 1
  fi
  log "Latest raw file: $latest_raw"
  run python3 assemble.py --file "$latest_raw"

  local latest_email
  latest_email=$(ls -t "$PROJECT_DIR"/email/output/fizz_email_*.html 2>/dev/null | head -1 || true)
  if [ -z "$latest_email" ]; then
    log "ERROR: No fizz_email_*.html found in email/output/"
    exit 1
  fi
  log "Assembled email: $latest_email"

  # Step 5: Send
  log "STEP 5/5: Sending email..."
  if [ -z "$TEST_EMAIL_RECIPIENT" ]; then
    echo -n "  Test recipient email: "
    read -r TEST_EMAIL_RECIPIENT
  fi
  if ask_yn "  Send test email to $TEST_EMAIL_RECIPIENT?"; then
    run python3 send.py --to "$TEST_EMAIL_RECIPIENT" --file "$latest_email"
    log "Test email sent."
  else
    log "Skipped test email."
  fi

  local mailing_list="$PROJECT_DIR/.mailing_list"
  if [ -f "$mailing_list" ] && [ -s "$mailing_list" ]; then
    local count
    count=$(grep -cve '^\s*$' "$mailing_list" || true)
    echo ""
    log "Mailing list found: $count recipient(s) in .mailing_list"
    if ask_yn "  Send to the full mailing list ($count recipients)?"; then
      run python3 send.py --file "$latest_email"
      log "Sent to mailing list."
    else
      log "Skipped mailing list send."
    fi
  else
    log "No .mailing_list found (or it is empty) — skipping bulk send."
    log "Create .mailing_list with one email address per line to enable it."
  fi

  log "=== FizzBuzz Daily Email — Done ==="
  log "Log saved to: $LOG_FILE"
}

# ══════════════════════════════════════════════════════════════════════════════
# AUTO MODE (unattended — for cron / GitHub Actions)
# ══════════════════════════════════════════════════════════════════════════════
# No prompts. Configuration comes from the environment (or .env locally):
#   Required: REFRESH_TOKEN, FIREBASE_API_KEY, ANTHROPIC_API_KEY,
#             SMTP_PASSWORD, and SMTP_USER (or SENDER_EMAIL)
#   Recipient (one of): FIZZ_RECIPIENT, FIZZ_MAILING_LIST (one address per
#             line), an existing .mailing_list file, or TEST_EMAIL_RECIPIENT
#   Optional: FIZZ_API_BASE, COMMUNITY, ANTHROPIC_BASE_URL, SMTP_HOST,
#             SMTP_PORT, SENDER_EMAIL, SENDER_NAME
# Exits non-zero on any failure (set -euo pipefail is already active).
auto_mode() {
  log "=== FizzBuzz Daily Email — Auto Mode ==="
  log "Project: $PROJECT_DIR"
  trap 'log "ERROR: auto mode failed (line $LINENO)."' ERR

  local missing=()
  local var
  for var in REFRESH_TOKEN FIREBASE_API_KEY ANTHROPIC_API_KEY SMTP_PASSWORD; do
    if [ -z "${!var:-}" ]; then missing+=("$var"); fi
  done
  if [ -z "${SMTP_USER:-}" ] && [ -z "${SENDER_EMAIL:-}" ]; then
    missing+=("SMTP_USER (or SENDER_EMAIL)")
  fi
  if [ "${#missing[@]}" -gt 0 ]; then
    log "ERROR: missing required environment variable(s): ${missing[*]}"
    return 1
  fi

  # Resolve recipient(s) without prompting. A mailing list, if present,
  # takes precedence over a single recipient.
  local mailing_list="$PROJECT_DIR/.mailing_list"
  if [ -n "${FIZZ_MAILING_LIST:-}" ]; then
    printf '%s\n' "$FIZZ_MAILING_LIST" > "$mailing_list"
  fi
  local recipient="${FIZZ_RECIPIENT:-$TEST_EMAIL_RECIPIENT}"
  if [ -z "$recipient" ] && [ ! -s "$mailing_list" ]; then
    log "ERROR: no recipient configured. Set FIZZ_RECIPIENT or FIZZ_MAILING_LIST, or provide .mailing_list."
    return 1
  fi

  mkdir -p "$PROJECT_DIR/data" "$PROJECT_DIR/email/output" "$LOGS_DIR"

  # Step 1/5: scrape (same default as interactive mode: Top — This Week).
  log "STEP 1/5: Scraping Fizz (feed: home_top_week)..."
  cd "$PROJECT_DIR/scraping"
  run node top-feed.mjs --feed home_top_week

  # Steps 2-5 run from email/, matching interactive mode.
  cd "$PROJECT_DIR/email"

  log "STEP 2/5: Sanitizing data..."
  run python3 sanitize.py

  log "STEP 3/5: Generating email content..."
  run python3 generate-email.py

  log "STEP 4/5: Assembling email..."
  local latest_raw latest_email
  latest_raw=$(ls -t "$PROJECT_DIR"/email/output/fizz_raw_*.html 2>/dev/null | head -1 || true)
  if [ -z "$latest_raw" ]; then
    log "ERROR: no fizz_raw_*.html found in email/output after generation."
    return 1
  fi
  log "Latest raw file: $latest_raw"
  run python3 assemble.py --file "$latest_raw"
  latest_email=$(ls -t "$PROJECT_DIR"/email/output/fizz_email_*.html 2>/dev/null | head -1 || true)
  if [ -z "$latest_email" ]; then
    log "ERROR: no fizz_email_*.html found in email/output after assembly."
    return 1
  fi
  log "Assembled email: $latest_email"

  log "STEP 5/5: Sending email..."
  if [ -s "$mailing_list" ]; then
    log "Sending to mailing list ($mailing_list)..."
    run python3 send.py --list "$mailing_list" --file "$latest_email"
  else
    log "Sending to $recipient..."
    run python3 send.py --to "$recipient" --file "$latest_email"
  fi

  trap - ERR
  log "=== FizzBuzz Daily Email — Auto Mode Done ==="
  log "Log saved to: $LOG_FILE"
}

if [ "$MODE" = "auto" ]; then
  auto_mode
else
  interactive_mode
fi
