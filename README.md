# Swift Compiler Explorer

A local web-based tool for exploring the complete Swift compilation pipeline. See how your Swift code transforms through every stage: AST → SIL → LLVM IR → Assembly.

## Installation

```bash
cd swift-ast-explorer
swift build -c release
```

## Usage

```bash
# Start the server
.build/release/swift-ast-explorer

# Then open http://127.0.0.1:8080 in your browser
```

## Features

### Compilation Pipeline Tabs

1. **Source** - Your original Swift code with syntax highlighting
2. **AST** - Abstract Syntax Tree (parsing stage)
3. **SIL (Raw)** - Swift Intermediate Language before optimization
4. **SIL (Optimized)** - SIL after mandatory and general optimizations  
5. **LLVM IR** - Low-Level Virtual Machine intermediate representation
6. **Assembly** - Final native machine code (arm64 or x86_64)

### Input Methods
- **Path input**: Enter any path to a `.swift` file or project directory
- **Code editor**: Write Swift code directly in the browser

### AST Visualization
- Collapsible tree view
- Color-coded node type badges
- Search and filter by node type
- Adjustable depth limit

### Syntax Highlighting
Each compiler stage has specialized syntax highlighting:
- SIL: Keywords, labels, function references, types
- LLVM IR: Instructions, registers, labels, types
- Assembly: Instructions, registers, directives, labels

## What You Can Learn

### From SIL
- How ARC (retain/release) works
- How generics get specialized
- How closures capture values
- How method dispatch works (static vs dynamic)

### From LLVM IR  
- Low-level memory operations
- How Swift maps to a generic assembly-like language
- Optimization effects (inlining, dead code elimination)

### From Assembly
- Actual CPU instructions
- Calling conventions
- Register allocation
- Platform-specific code generation

## Requirements

- macOS 13.0+
- Swift 5.9+
- Xcode Command Line Tools (for `swiftc`)
