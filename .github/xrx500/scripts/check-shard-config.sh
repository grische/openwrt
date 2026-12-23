#!/bin/sh
set -eu

awk '
	FILENAME == ARGV[1] {
		if ($0 ~ /^# CONFIG_[^[:space:]=]+ is not set$/) {
			name = $0
			sub(/^# /, "", name)
			sub(/ is not set$/, "", name)
			disabled[name] = 1
		}
		next
	}
	/^CONFIG_[^[:space:]=]+=[ym]$/ {
		split($0, entry, "=")
		if (entry[1] in disabled) {
			print "::error::" entry[1] " was enabled despite shard.config."
			failed = 1
		}
	}
	END { exit failed }
' "$1" "$2"
