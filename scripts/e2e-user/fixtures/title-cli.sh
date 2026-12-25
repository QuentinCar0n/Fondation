#!/bin/sh
# Stands in for the `claude` the daemon asks for a chat title (TT1): any other call fails. It
# answers after 3 s, so the scenario can see the chat before it has its title.
case "$*" in *'conversation titles'*) ;; *) exit 1 ;; esac
cat > /dev/null
sleep 3
echo '{"type":"result","is_error":false,"result":"Weekend hiking plan"}'
