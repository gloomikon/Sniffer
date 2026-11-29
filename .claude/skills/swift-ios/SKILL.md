---
name: swift-ios
description: Swift and SwiftUI development expert. Use when working with 
  iOS/macOS projects, SwiftUI views, Swift concurrency, or Apple frameworks.
---
# Swift & iOS Development

## Modern Patterns (Always Prefer)
- Swift 6 concurrency (async/await, actors, Sendable)
- @Observable macro over ObservableObject
- SwiftUI-first, UIKit only when necessary
- Extension-based architecture
- Swift Package Manager over CocoaPods

## Code Style
- 4-space indentation
- Guard-let over if-let for early returns
- Protocol-oriented design
- Comprehensive documentation comments

## Common Gotchas
- Always mark MainActor for UI updates
- Use weak self in closures capturing self
- Prefer value types (struct) over reference types (class)
