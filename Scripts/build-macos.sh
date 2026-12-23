#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != Darwin ]]; then
  echo "The iOS app build requires macOS and Xcode 27. Use WSL for protocol tests." >&2
  exit 1
fi
for tool in python3 git rustup cargo rg xcodegen xcodebuild; do
  command -v "$tool" >/dev/null || { echo "Missing build tool: $tool" >&2; exit 1; }
done
# Drain all output: grep -q can close the pipe before xcodebuild writes its
# build-number line, which makes xcodebuild crash under pipefail.
xcodebuild -version | grep -E '^Xcode 27(\.|$)' >/dev/null || { echo 'Select Xcode 27 with xcode-select.' >&2; exit 1; }
python3 Scripts/test-bootstrap.py
python3 Scripts/bootstrap.py
# V3: use a short-lived in-memory candidate, never a cached verification result.
(
  cd .build/devicehub
  patchfile="$(mktemp)"
  trap 'rm -f "$patchfile"' EXIT
  cat > "$patchfile" <<'SKYDIVE_PATCH'
--- a/Packages/DeviceHubKit/Sources/DeviceHubTransport/RemotePairingBonjourTransport.swift
+++ b/Packages/DeviceHubKit/Sources/DeviceHubTransport/RemotePairingBonjourTransport.swift
@@ -25,6 +25,7 @@
                 [RemotePairingAvailability],
                 Error
             >.Continuation
+        var usedWarmHint = false
         var didStart = false
         var knownDevices: [KnownRemotePairingDevice]
         var matchesByServiceName: [String: DeviceID] = [:]
@@ -53,6 +54,25 @@
     private let browser: BonjourBrowserClient
     var activeCandidateDeviceID: DeviceID?
     var activeCandidateServiceKey: String?
+    #if os(iOS)
+    var warmHint: (id: DeviceID, key: String, service: ValidatedRemotePairingService, time: ContinuousClock.Instant)?
+    private func retryWarmHint(_ token: UUID) {
+        guard var state = browsingState, state.token == token, state.didStart,
+              state.knownDevices.count == 1, state.servicesByName.isEmpty,
+              state.nextCandidateRevision == 0, let hint = warmHint else { return }
+        warmHint = nil
+        guard hint.time.duration(to: ContinuousClock.now) < .seconds(600),
+              !claimedDeviceIDs.contains(hint.id),
+              (try? KnownDeviceResolver.resolve(hint.service, among: state.knownDevices)) == hint.id else { return }
+        state.usedWarmHint = true
+        state.nextCandidateRevision += 1
+        state.revisionsByServiceName[hint.key] = state.nextCandidateRevision
+        state.servicesByName[hint.key] = hint.service
+        enqueueCandidateVerification(hint.key, state: &state)
+        browsingState = state
+        startCandidateVerificationIfNeeded(token: token)
+    }
+    #endif
     var browsingState: BrowsingState?
     var candidateVerificationTask: Task<Void, Never>?
     var candidateVerificationToken: UUID?
@@ -414,6 +434,14 @@
         for event in pendingEvents {
             await receiveBrowserEvent(event, token: token)
         }
+        #if os(iOS)
+        if warmHint != nil {
+            Task { [weak self] in
+                do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
+                await self?.retryWarmHint(token)
+            }
+        }
+        #endif
     }
 
     private func receiveBrowserEvent(
--- a/Packages/DeviceHubKit/Sources/DeviceHubTransport/RemotePairingBonjourTransport+CandidateVerification.swift
+++ b/Packages/DeviceHubKit/Sources/DeviceHubTransport/RemotePairingBonjourTransport+CandidateVerification.swift
@@ -168,6 +168,12 @@
         activeCandidateServiceKey = nil
         if let verifiedDeviceID {
             state.rejectedServiceNames.remove(job.serviceKey)
+            #if os(iOS)
+            // Cache a hint only after the existing verifier succeeds.
+            if !state.usedWarmHint {
+                warmHint = (verifiedDeviceID, job.serviceKey, job.service, ContinuousClock.now)
+            }
+            #endif
             state.matchesByServiceName[job.serviceKey] = verifiedDeviceID
             browsingState = state
             yieldAvailability(state)
SKYDIVE_PATCH
  if git apply --check "$patchfile" 2>/dev/null; then
    git apply "$patchfile"
  else
    git apply --reverse --check "$patchfile"
  fi
  echo 'Skydive V3 warm discovery patch ready'
)
export RUSTUP_TOOLCHAIN=1.95.0
rustup toolchain install "$RUSTUP_TOOLCHAIN" --profile minimal
rustup target add --toolchain "$RUSTUP_TOOLCHAIN" aarch64-apple-ios aarch64-apple-ios-sim
cargo build --release --locked --manifest-path Vendor/EMProxy/Cargo.toml --target aarch64-apple-ios
bash Scripts/build-glide-pairing.sh
xcodegen generate --spec project.yml
xcodebuild -resolvePackageDependencies -project CellUseDemo.xcodeproj -scheme CellUseDemo
# This compiles the actual device target without importing any signing credentials.
xcodebuild -project CellUseDemo.xcodeproj -scheme CellUseDemo \
  -skipMacroValidation \
  -configuration Debug -destination 'generic/platform=iOS' \
  -derivedDataPath .build/DerivedData CODE_SIGNING_ALLOWED=NO build
echo 'Unsigned device app: .build/DerivedData/Build/Products/Debug-iphoneos/CellUseDemo.app'
python3 Scripts/package-unsigned.py
python3 - <<'PY'
from zipfile import ZipFile
with ZipFile(".build/cell-use-demo-unsigned.ipa") as z:
    assert not any("GlideTunnel.appex" in p for p in z.namelist())
    print("External VPN package check passed")
PY
bash Scripts/test-reconnect.sh
echo 'For installation, open CellUseDemo.xcodeproj and select your signing team and connected iPhone.'
# Run integration tests after packaging so a failed host-only diagnostic can be
# investigated on the phone. Failure still fails this script and the CI job.
swift test
swift test --package-path Runtime
