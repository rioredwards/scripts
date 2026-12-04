#!/bin/bash
# Last two commits as a small table: hash | subject | author, then each commit's change summary.

git log --pretty=format:"%h%x09%s%x09%an" -n 2 --shortstat | awk -F'\t' '
BEGIN {
  separator = "___________________________________________________________________________________________";
  print separator;
}
NF >= 3 {
  if (open) print separator;
  message = $2;
  if (length(message) > 58) message = substr(message, 1, 58) "...";
  printf("%-8s | %-61s | %s\n", $1, message, $3);
  open = 1;
  next;
}
/changed/ {
  sub(/^ +/, "");
  printf("%21s | %-75s |\n", "", $0);
}
END { if (open) print separator; }'
