#!/bin/bash
# Lets the app write down when it is asked for the About panel or the history, and when it hides itself. Temporary.
f=Sources/Beacon/App/appmenu.swift
perl -0pi -e 's/(\@objc func showAbout\(_ sender: Any\?\) \{\n)/$1        NSLog("TRY about chosen, active \\(NSApp.isActive), hidden \\(NSApp.isHidden)")\n        defer { NSLog("TRY about shown: \\(NSApp.windows.map { "\\(type(of: \$0)) \\(\$0.isVisible) \\(\$0.styleMask.contains(.titled))" })") }\n/' $f
perl -0pi -e 's/queue: \.main\) \{ _ in\n/queue: .main) { note in\n            let closing = note.object.map { "\\(type(of: \$0))" } ?? "-"; NSLog("TRY closes: \\(closing)")\n/' $f
perl -0pi -e 's/windows: app\.windows\) \{ app\.hide\(nil\) \}/windows: app.windows) { NSLog("TRY hides after \\(closing)"); app.hide(nil) }/' $f
grep -n "TRY" $f
