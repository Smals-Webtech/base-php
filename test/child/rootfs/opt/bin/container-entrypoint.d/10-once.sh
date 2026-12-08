#!/usr/bin/env bash
# Late hook: it relies on what the boot hook rendered.
cp /opt/etc/child/greeting /app/var/child-once
