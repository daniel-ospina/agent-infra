# Sourced by the installed cell Pi launcher before exec. Keep other keys.env
# assignments isolated from Pi's launch environment.
cell_research_env() {
  local key_file="$1" mode
  export CELL_RESEARCH_LAUNCH=1
  if [[ ! ${PERPLEXITY_API_KEY:-} =~ [^[:space:]] ]] && [ -f "$key_file" ] && [ -O "$key_file" ]; then
    mode="$(stat -L -c '%a' "$key_file" 2>/dev/null || stat -L -f '%Lp' "$key_file" 2>/dev/null)" || return 0
    # Treat an unrecognized mode or a group/other write bit as unsafe.
    [[ "$mode" =~ ^[0-7]{1,2}[0145][0145]$ ]] || return 0
    PERPLEXITY_API_KEY="$(
      unset PERPLEXITY_API_KEY
      . "$key_file" >/dev/null 2>&1 || exit 1
      printf '%s' "${PERPLEXITY_API_KEY:-}"
    )" || unset PERPLEXITY_API_KEY
  fi
  export PERPLEXITY_API_KEY
}

# Keep both the assignment and the source out of shell traces.
case $- in
  *x*) { set +x; } 2>/dev/null
       cell_research_env "$1"
       set -x ;;
  *)   cell_research_env "$1" ;;
esac
