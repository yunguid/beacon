#!/bin/bash
# Lets the app write down when it is asked for the history, and when it hides itself. Temporary.
f=Sources/Beacon/App/appmenu.swift
perl -0pi -e 's/let closed = note\.object as\? NSWindow\n/let closed = note.object as? NSWindow\n            let name = note.object.map { "\\(type(of: \$0))" } ?? "-"; NSLog("TRY closes: \\(name)")\n/' $f
perl -0pi -e 's/windows: app\.windows\) \{ app\.hide\(nil\) \}/windows: app.windows) { NSLog("TRY hides after \\(name)"); app.hide(nil) }/' $f
perl -0pi -e 's/(    func show\(\) \{\n)/$1        NSLog("TRY history chosen, active \\(NSApplication.shared.isActive), hidden \\(NSApplication.shared.isHidden)")\n/' Sources/Beacon/UI/historywindow.swift
grep -n "TRY" $f Sources/Beacon/UI/historywindow.swift
