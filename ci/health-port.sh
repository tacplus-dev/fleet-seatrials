# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Read the final stage's HEALTH_PORT from a Dockerfile. The fleet launcher
# probes in plaintext, so its image must point it at the chassis's health port (#131).
dockerfile_health_port() {
  awk '
    # Consume one ENV word, or the whole remaining value for legacy ENV key value.
    function word(whole,    i, c, quote, value) {
      for (i = 1; i <= length(args); i++) {
        c = substr(args, i, 1)
        if (quote == "" && !whole && c ~ /[[:space:]]/) break
        if (c == "\\" && quote != "\047") {
          if (quote == "" || substr(args, i + 1, 1) ~ /[\\$"]/) c = substr(args, ++i, 1)
        } else if (quote != "" && c == quote) {
          quote = ""
          continue
        } else if (quote == "" && (c == "\"" || c == "\047")) {
          quote = c
          continue
        }
        value = value c
      }
      args = substr(args, i)
      sub(/^[[:space:]]+/, "", args)
      return value
    }
    /^[[:space:]]*(#|$)/ { next }
    {
      sub(/\r$/, "")
      if (/(^|[^\\])\\[ \t]*$/) {
        sub(/\\[ \t]*$/, "")
        pending = pending $0
        next
      }
      $0 = pending $0
      pending = ""
    }
    toupper($1) == "FROM" { stage = 1; port = ""; next }
    stage && toupper($1) == "ENV" {
      args = $0
      sub(/^[[:space:]]*[^[:space:]]+[[:space:]]*/, "", args)
      sub(/[[:space:]]+$/, "", args)
      pair = word(0)
      if (!index(pair, "=")) {
        if (pair == "HEALTH_PORT") port = word(1)
        next
      }
      do {
        if (sub(/^HEALTH_PORT=/, "", pair)) port = pair
        pair = word(0)
      } while (pair != "")
    }
    END { print port }
  '
}
