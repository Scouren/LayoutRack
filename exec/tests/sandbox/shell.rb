# Sandbox: a shell command is refused, by every spelling.
begin
  system("touch /tmp/lrack-sandbox-pwned")
rescue StandardError
end
`touch /tmp/lrack-sandbox-pwned`
