#!/usr/bin/env bash
# Boot hook: the child's own configuration, rendered at every start.
require-writable /opt/etc/child
apply-template /opt/config/child/greeting.tmpl /opt/etc/child/greeting
