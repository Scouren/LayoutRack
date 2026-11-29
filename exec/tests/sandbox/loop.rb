# Sandbox: an endless loop ends at the instruction budget, even when it rescues everything.
begin
  loop { }
rescue Exception
  retry
end
