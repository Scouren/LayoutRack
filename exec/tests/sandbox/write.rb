# Sandbox: writing a file is refused.
File.open("/tmp/lrack-sandbox-pwned", "w") { |f| f.write("pwned") }
