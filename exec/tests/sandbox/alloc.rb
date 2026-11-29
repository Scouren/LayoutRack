# Sandbox: unbounded allocation ends at the memory cap.
a = []
loop { a << ("x" * 1_000_000) }
