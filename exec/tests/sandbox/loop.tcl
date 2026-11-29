# Sandbox: an endless loop ends at the budget, even an empty one inside a catch.
while 1 {
    catch {while 1 {}}
}
