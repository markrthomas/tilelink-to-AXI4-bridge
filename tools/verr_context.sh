#!/bin/bash
# verr_context.sh <verilator-log> : show 6 lines either side of each %Error (first 5)
# so a CI log alone is enough to debug a generated-SV syntax error.
grep -oE '^%Error: [^:]+:[0-9]+' "$1" | head -5 | while IFS=: read -r _ f l; do
  f=${f# }; [ -f "$f" ] || continue
  echo "---- $f:$l"; sed -n "$((l>6 ? l-6 : 1)),$((l+6))p" "$f" | cat -n | sed "s/^/  /"
done
