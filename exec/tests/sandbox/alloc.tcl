# Sandbox: unbounded allocation ends at the memory cap.
set s x
while 1 {
    append s $s
}
