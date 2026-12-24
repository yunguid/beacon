#!/bin/bash
# Lets the app use try/fakewifi.swift in place of the radio, and calls every port Wi-Fi. Temporary.
cp try/fakewifi.swift Sources/Beacon/Monitoring/ || exit 1
perl -pi -e 's/\{ \$0 \? CWWiFiClient\(\) : CWWiFiClient\.shared\(\) \}/{ _ in PretendClient() }/' Sources/Beacon/Monitoring/wifisource.swift
perl -pi -e 's/ = p; port = nil/ = p.isEmpty ? p : PortName.wifi; port = nil/' Sources/Beacon/Monitoring/identity.swift
grep -c "PretendClient()" Sources/Beacon/Monitoring/wifisource.swift; grep -c "PortName.wifi; port = nil" Sources/Beacon/Monitoring/identity.swift
