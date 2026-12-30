# Firmware update fixture

`3.0.21.zip` is a synthetic MCUmgr update package, not firmware. `make-fixture.py` builds it: the same layout as Omi's public CV1 3.0.21 release (`manifest.json`, `omi.signed.bin` as image 0, `ipc_radio.bin` as image 1), but each image is an MCUboot header, filler bytes and a SHA-256 TLV. Both headers carry the historical `0.0.0+0` version, which Recap allows only through public version 3.0.21; later releases must have an application header version matching their release.

`release-3.0.21.json` is the public GitHub release metadata for `Omi_CV1_v3.0.21` (BasedHardware/omi), retrieved 2026-11-12, with the zip asset's size and digest rewritten by the script to match the synthetic zip.

Tests use these recorded bytes. They never discover, connect to, or imitate a pendant. Nordic's package parser is exercised on the zip without creating a Bluetooth transport.
