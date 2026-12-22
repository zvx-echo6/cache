# Cache patch for Workmanager Apple 0.9.11

This directory contains the pinned pub.dev release of `workmanager_apple` under its original license. The published archive SHA-256 from the Cache lockfile was `9e0ca0b857df986b37ca964ffa3b21990e1bc0f7935356a9706b47e5b71a7524`.

The iOS processing handler now reports the background worker’s result to BGTaskScheduler and treats cancellation as failure. A rejected processing submission propagates through the existing Pigeon callback to Dart. Cache resolves this copy through its local dependency override.
