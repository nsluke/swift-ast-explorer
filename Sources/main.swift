import Foundation
import SwiftSyntax
import SwiftParser
import Vapor

// MARK: - AST Models

struct ASTNode: Content {
    let kind: String
    let text: String?
    let startOffset: Int
    let endOffset: Int
    let startLine: Int
    let startColumn: Int
    let children: [ASTNode]?
    let name: String?
    let nodeType: String?
}

struct FileAST: Content {
    let filePath: String
    let fileName: String
    let ast: ASTNode
}

struct ProjectAST: Content {
    let projectPath: String
    let generatedAt: String
    let totalFiles: Int
    let files: [FileAST]
}

struct ParseRequest: Content {
    let path: String
}

struct ParseSourceRequest: Content {
    let source: String
    let fileName: String?
}

struct CompilerStageRequest: Content {
    let source: String
    let stage: String // "sil-raw", "sil", "llvm-ir", "assembly"
}

struct CompilerStageResponse: Content {
    let stage: String
    let output: String
    let success: Bool
    let error: String?
}

// MARK: - Source Location Calculator

class SourceLocationConverter {
    private let source: String
    private var lineStarts: [String.Index] = []
    
    init(source: String) {
        self.source = source
        computeLineStarts()
    }
    
    private func computeLineStarts() {
        lineStarts.append(source.startIndex)
        for (index, char) in source.enumerated() {
            if char == "\n" {
                let nextIndex = source.index(source.startIndex, offsetBy: index + 1, limitedBy: source.endIndex) ?? source.endIndex
                lineStarts.append(nextIndex)
            }
        }
    }
    
    func location(at offset: Int) -> (line: Int, column: Int) {
        let targetIndex = source.utf8.index(source.utf8.startIndex, offsetBy: offset, limitedBy: source.utf8.endIndex) ?? source.utf8.endIndex
        
        var line = 1
        for (idx, lineStart) in lineStarts.enumerated() {
            if targetIndex < lineStart {
                break
            }
            line = idx + 1
        }
        
        let lineStartIndex = lineStarts[line - 1]
        let column = source.distance(from: lineStartIndex, to: String.Index(targetIndex, within: source) ?? lineStartIndex) + 1
        
        return (line, max(1, column))
    }
}

// MARK: - AST Converter

class ASTConverter {
    let source: String
    let locationConverter: SourceLocationConverter
    
    init(source: String) {
        self.source = source
        self.locationConverter = SourceLocationConverter(source: source)
    }
    
    func convert(_ node: Syntax, depth: Int = 0) -> ASTNode? {
        if node.is(TokenSyntax.self) {
            return nil
        }
        
        let startOffset = node.position.utf8Offset
        let endOffset = node.endPosition.utf8Offset
        let startLoc = locationConverter.location(at: startOffset)
        
        let (name, nodeType) = extractMetadata(from: node)
        
        var children: [ASTNode]? = nil
        let childNodes = node.children(viewMode: .sourceAccurate).compactMap { convert($0, depth: depth + 1) }
        if !childNodes.isEmpty {
            children = childNodes
        }
        
        return ASTNode(
            kind: String(describing: node.kind),
            text: nil,
            startOffset: startOffset,
            endOffset: endOffset,
            startLine: startLoc.line,
            startColumn: startLoc.column,
            children: children,
            name: name,
            nodeType: nodeType
        )
    }
    
    private func extractMetadata(from node: Syntax) -> (name: String?, nodeType: String?) {
        if let funcDecl = node.as(FunctionDeclSyntax.self) {
            return (funcDecl.name.text, "function")
        }
        if let classDecl = node.as(ClassDeclSyntax.self) {
            return (classDecl.name.text, "class")
        }
        if let structDecl = node.as(StructDeclSyntax.self) {
            return (structDecl.name.text, "struct")
        }
        if let enumDecl = node.as(EnumDeclSyntax.self) {
            return (enumDecl.name.text, "enum")
        }
        if let protocolDecl = node.as(ProtocolDeclSyntax.self) {
            return (protocolDecl.name.text, "protocol")
        }
        if let varDecl = node.as(VariableDeclSyntax.self) {
            let names = varDecl.bindings.compactMap { $0.pattern.as(IdentifierPatternSyntax.self)?.identifier.text }
            return (names.joined(separator: ", "), "variable")
        }
        if let typeAlias = node.as(TypeAliasDeclSyntax.self) {
            return (typeAlias.name.text, "typealias")
        }
        if let extensionDecl = node.as(ExtensionDeclSyntax.self) {
            return (extensionDecl.extendedType.description.trimmingCharacters(in: .whitespaces), "extension")
        }
        if let importDecl = node.as(ImportDeclSyntax.self) {
            let path = importDecl.path.map { $0.name.text }.joined(separator: ".")
            return (path, "import")
        }
        
        return (nil, nil)
    }
}

// MARK: - Compiler Stage Runner

func findSwiftCompiler() -> String {
    // Try common locations
    let paths = [
        "/usr/bin/swiftc",
        "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc",
        "/Library/Developer/CommandLineTools/usr/bin/swiftc"
    ]
    
    for path in paths {
        if FileManager.default.fileExists(atPath: path) {
            return path
        }
    }
    
    // Try using `which` to find it
    let whichProcess = Process()
    whichProcess.executableURL = URL(fileURLWithPath: "/usr/bin/which")
    whichProcess.arguments = ["swiftc"]
    
    let pipe = Pipe()
    whichProcess.standardOutput = pipe
    
    do {
        try whichProcess.run()
        whichProcess.waitUntilExit()
        
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        if let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !path.isEmpty {
            return path
        }
    } catch {}
    
    // Default fallback
    return "/usr/bin/swiftc"
}

func runSwiftCompiler(source: String, stage: String) async throws -> CompilerStageResponse {
    // Create a temporary file for the source
    let tempDir = FileManager.default.temporaryDirectory
    let sourceFile = tempDir.appendingPathComponent("temp_\(UUID().uuidString).swift")
    
    defer {
        try? FileManager.default.removeItem(at: sourceFile)
    }
    
    do {
        try source.write(to: sourceFile, atomically: true, encoding: .utf8)
    } catch {
        return CompilerStageResponse(
            stage: stage,
            output: "",
            success: false,
            error: "Failed to write temp file: \(error.localizedDescription)"
        )
    }
    
    // Determine the compiler flags based on stage
    var arguments: [String]
    
    switch stage {
    case "sil-raw":
        arguments = ["-emit-silgen", sourceFile.path]
    case "sil":
        arguments = ["-emit-sil", "-O", sourceFile.path]
    case "llvm-ir":
        arguments = ["-emit-ir", "-O", sourceFile.path]
    case "assembly":
        arguments = ["-emit-assembly", "-O", sourceFile.path]
    default:
        return CompilerStageResponse(
            stage: stage,
            output: "",
            success: false,
            error: "Unknown stage: \(stage)"
        )
    }
    
    // Find swiftc
    let swiftcPath = findSwiftCompiler()
    
    guard FileManager.default.fileExists(atPath: swiftcPath) else {
        return CompilerStageResponse(
            stage: stage,
            output: "",
            success: false,
            error: "Swift compiler not found. Please install Xcode or Command Line Tools."
        )
    }
    
    // Run swiftc
    let process = Process()
    process.executableURL = URL(fileURLWithPath: swiftcPath)
    process.arguments = arguments
    
    let outputPipe = Pipe()
    let errorPipe = Pipe()
    process.standardOutput = outputPipe
    process.standardError = errorPipe
    
    do {
        try process.run()
        process.waitUntilExit()
        
        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        
        let output = String(data: outputData, encoding: .utf8) ?? ""
        let errorOutput = String(data: errorData, encoding: .utf8) ?? ""
        
        if process.terminationStatus == 0 {
            // If output is empty but no error, something might be wrong
            if output.isEmpty && errorOutput.isEmpty {
                return CompilerStageResponse(
                    stage: stage,
                    output: "// No output generated",
                    success: true,
                    error: nil
                )
            }
            return CompilerStageResponse(
                stage: stage,
                output: output.isEmpty ? errorOutput : output,
                success: true,
                error: nil
            )
        } else {
            return CompilerStageResponse(
                stage: stage,
                output: output,
                success: false,
                error: errorOutput.isEmpty ? "Compilation failed with exit code \(process.terminationStatus)" : errorOutput
            )
        }
    } catch {
        return CompilerStageResponse(
            stage: stage,
            output: "",
            success: false,
            error: "Failed to run compiler: \(error.localizedDescription)"
        )
    }
}

// MARK: - File Discovery

func findSwiftFiles(in directory: String) throws -> [String] {
    let fileManager = FileManager.default
    var swiftFiles: [String] = []
    
    let skipDirs = Set(["Pods", "Carthage", ".build", "DerivedData", "build", ".git", "vendor", ".swiftpm"])
    
    let enumerator = fileManager.enumerator(
        at: URL(fileURLWithPath: directory),
        includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
        options: [.skipsHiddenFiles]
    )
    
    while let url = enumerator?.nextObject() as? URL {
        if skipDirs.contains(url.lastPathComponent) {
            enumerator?.skipDescendants()
            continue
        }
        
        if url.pathExtension == "swift" {
            swiftFiles.append(url.path)
        }
    }
    
    return swiftFiles.sorted()
}

func parseSwiftFile(at path: String) throws -> FileAST {
    let source = try String(contentsOfFile: path, encoding: .utf8)
    let tree = Parser.parse(source: source)
    let converter = ASTConverter(source: source)
    
    guard let ast = converter.convert(Syntax(tree)) else {
        throw Abort(.internalServerError, reason: "Failed to convert AST")
    }
    
    let fileName = (path as NSString).lastPathComponent
    return FileAST(filePath: path, fileName: fileName, ast: ast)
}

func parseSwiftSource(_ source: String, fileName: String) -> FileAST {
    let tree = Parser.parse(source: source)
    let converter = ASTConverter(source: source)
    
    let ast = converter.convert(Syntax(tree)) ?? ASTNode(
        kind: "sourceFile",
        text: nil,
        startOffset: 0,
        endOffset: source.utf8.count,
        startLine: 1,
        startColumn: 1,
        children: nil,
        name: nil,
        nodeType: nil
    )
    
    return FileAST(filePath: fileName, fileName: fileName, ast: ast)
}

// MARK: - HTML Template

let htmlTemplate = ###"""
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Swift Compiler Explorer</title>
    <style>
        * { margin: 0; padding: 0; box-sizing: border-box; }
        
        body {
            font-family: 'SF Mono', 'Menlo', 'Monaco', 'Consolas', monospace;
            background: #1a1a2e;
            color: #e0e0e0;
            overflow: hidden;
        }

        .container { display: flex; height: 100vh; }

        /* Sidebar */
        .sidebar {
            width: 320px;
            background: #16213e;
            padding: 16px;
            display: flex;
            flex-direction: column;
            gap: 12px;
            border-right: 1px solid #0f3460;
            overflow-y: auto;
        }

        .sidebar h1 {
            font-size: 1.1rem;
            color: #e94560;
            font-weight: 600;
        }

        .input-section {
            display: flex;
            flex-direction: column;
            gap: 8px;
        }

        .input-section label {
            font-size: 0.7rem;
            color: #888;
            text-transform: uppercase;
            letter-spacing: 0.5px;
        }

        .path-input {
            display: flex;
            gap: 8px;
        }

        .path-input input {
            flex: 1;
            padding: 8px 10px;
            background: #0f3460;
            border: 1px solid #1a4a7a;
            border-radius: 6px;
            color: #eee;
            font-size: 0.8rem;
            font-family: inherit;
        }

        .btn {
            padding: 8px 14px;
            background: #e94560;
            border: none;
            border-radius: 6px;
            color: #fff;
            font-size: 0.8rem;
            cursor: pointer;
            transition: all 0.2s;
            font-family: inherit;
            white-space: nowrap;
        }

        .btn:hover { background: #ff6b6b; }
        .btn:disabled { background: #4a4a6a; cursor: not-allowed; }
        .btn-secondary { background: #0f3460; color: #ccc; }
        .btn-secondary:hover { background: #1a4a7a; color: #fff; }

        .divider {
            display: flex;
            align-items: center;
            gap: 10px;
            color: #4a4a6a;
            font-size: 0.75rem;
        }
        .divider::before, .divider::after {
            content: '';
            flex: 1;
            height: 1px;
            background: #0f3460;
        }

        /* Code editor area */
        .code-input-section {
            display: flex;
            flex-direction: column;
            gap: 8px;
        }

        .code-input-section textarea {
            width: 100%;
            height: 200px;
            padding: 10px;
            background: #0a0a15;
            border: 1px solid #1a4a7a;
            border-radius: 6px;
            color: #7dd3fc;
            font-size: 0.8rem;
            font-family: inherit;
            resize: vertical;
            line-height: 1.5;
        }

        .file-list {
            flex: 1;
            overflow-y: auto;
            min-height: 80px;
        }

        .file-item {
            padding: 8px 10px;
            background: #0f3460;
            border-radius: 6px;
            margin-bottom: 6px;
            cursor: pointer;
            transition: all 0.2s;
            display: flex;
            align-items: center;
            gap: 8px;
            font-size: 0.8rem;
        }

        .file-item:hover { background: #1a4a7a; }
        .file-item.active { background: #e94560; }

        .file-name {
            flex: 1;
            overflow: hidden;
            text-overflow: ellipsis;
            white-space: nowrap;
        }

        .stats {
            font-size: 0.75rem;
            color: #666;
            padding: 10px;
            background: #0f3460;
            border-radius: 6px;
        }
        .stats span { color: #e94560; font-weight: 600; }

        .search-box input {
            width: 100%;
            padding: 8px 10px;
            background: #0f3460;
            border: 1px solid #1a4a7a;
            border-radius: 6px;
            color: #eee;
            font-size: 0.8rem;
            font-family: inherit;
        }

        .controls {
            display: flex;
            flex-direction: column;
            gap: 10px;
            padding-top: 12px;
            border-top: 1px solid #0f3460;
        }

        .control-group label {
            font-size: 0.7rem;
            color: #888;
            text-transform: uppercase;
            letter-spacing: 0.5px;
            display: block;
            margin-bottom: 4px;
        }

        .control-group input[type="range"] {
            width: 100%;
            height: 4px;
            -webkit-appearance: none;
            background: #0f3460;
            border-radius: 2px;
            cursor: pointer;
        }

        .control-group input[type="range"]::-webkit-slider-thumb {
            -webkit-appearance: none;
            width: 14px;
            height: 14px;
            background: #e94560;
            border-radius: 50%;
            cursor: pointer;
        }

        /* Legend */
        .legend { padding-top: 12px; border-top: 1px solid #0f3460; }
        .legend h4 {
            font-size: 0.7rem;
            color: #888;
            text-transform: uppercase;
            letter-spacing: 0.5px;
            margin-bottom: 8px;
        }

        .legend-grid {
            display: grid;
            grid-template-columns: 1fr 1fr;
            gap: 4px;
        }

        .legend-item {
            display: flex;
            align-items: center;
            gap: 6px;
            font-size: 0.75rem;
            padding: 4px 6px;
            border-radius: 4px;
            cursor: pointer;
            transition: background 0.2s;
        }

        .legend-item:hover { background: rgba(255,255,255,0.05); }
        .legend-item.active { background: rgba(233, 69, 96, 0.2); }

        .legend-badge {
            width: 20px;
            height: 18px;
            border-radius: 3px;
            display: flex;
            align-items: center;
            justify-content: center;
            font-size: 0.7rem;
            font-weight: 600;
        }

        /* Main content */
        .main-content {
            flex: 1;
            display: flex;
            flex-direction: column;
            overflow: hidden;
        }

        /* Tabs */
        .tabs-bar {
            background: #16213e;
            padding: 0 20px;
            display: flex;
            gap: 0;
            border-bottom: 1px solid #0f3460;
        }

        .tab {
            padding: 14px 20px;
            background: transparent;
            border: none;
            color: #888;
            font-size: 0.85rem;
            cursor: pointer;
            transition: all 0.2s;
            font-family: inherit;
            border-bottom: 2px solid transparent;
            margin-bottom: -1px;
        }

        .tab:hover { color: #ccc; background: rgba(255,255,255,0.03); }
        .tab.active {
            color: #e94560;
            border-bottom-color: #e94560;
            background: rgba(233, 69, 96, 0.05);
        }

        .tab-badge {
            display: inline-block;
            padding: 2px 6px;
            background: #0f3460;
            border-radius: 10px;
            font-size: 0.65rem;
            margin-left: 6px;
            color: #888;
        }

        .tab.active .tab-badge {
            background: rgba(233, 69, 96, 0.3);
            color: #e94560;
        }

        /* Header bar */
        .header-bar {
            background: #12121f;
            padding: 10px 20px;
            display: flex;
            align-items: center;
            gap: 16px;
            border-bottom: 1px solid #0f3460;
        }

        .header-bar h2 {
            font-size: 0.9rem;
            color: #e94560;
            font-weight: 600;
        }

        .header-bar .file-path {
            font-size: 0.75rem;
            color: #666;
            flex: 1;
            overflow: hidden;
            text-overflow: ellipsis;
            white-space: nowrap;
        }

        .toolbar {
            display: flex;
            gap: 8px;
        }

        .toolbar .btn {
            padding: 6px 12px;
            font-size: 0.75rem;
        }

        /* Content panels */
        .tab-content {
            flex: 1;
            overflow: hidden;
            display: none;
        }

        .tab-content.active { 
            display: flex; 
            flex-direction: column; 
        }

        .content-area {
            flex: 1;
            overflow: auto;
            padding: 20px;
            background: #12121f;
            display: flex;
            flex-direction: column;
        }

        /* AST Tree */
        .tree-view {
            flex: 1;
            font-size: 13px;
            line-height: 1.6;
            white-space: pre;
            overflow: auto;
            min-height: 200px;
        }

        .tree-line {
            display: flex;
            align-items: center;
            padding: 1px 0;
            border-radius: 3px;
            transition: background 0.1s;
        }

        .tree-line:hover { background: rgba(255,255,255,0.03); }
        .tree-line.highlighted { background: rgba(233, 69, 96, 0.15); }

        .tree-indent { color: #3a3a5a; user-select: none; }
        .tree-toggle {
            width: 16px;
            cursor: pointer;
            user-select: none;
            color: #666;
            text-align: center;
        }
        .tree-toggle:hover { color: #e94560; }

        .tree-badge {
            display: inline-flex;
            align-items: center;
            justify-content: center;
            width: 22px;
            height: 18px;
            border-radius: 3px;
            font-size: 0.7rem;
            font-weight: 600;
            margin-right: 6px;
            flex-shrink: 0;
        }

        .tree-kind { color: #a0a0c0; }
        .tree-name { color: #7dd3fc; margin-left: 4px; }
        .tree-location { color: #4a4a6a; margin-left: 8px; font-size: 0.85em; }

        .badge-function { background: #e94560; color: #fff; }
        .badge-class { background: #06b6d4; color: #fff; }
        .badge-struct { background: #10b981; color: #fff; }
        .badge-enum { background: #f59e0b; color: #fff; }
        .badge-protocol { background: #ec4899; color: #fff; }
        .badge-variable { background: #84cc16; color: #fff; }
        .badge-extension { background: #14b8a6; color: #fff; }
        .badge-import { background: #8b5cf6; color: #fff; }
        .badge-typealias { background: #f97316; color: #fff; }
        .badge-default { background: #4a4a6a; color: #ccc; }

        /* Code view (for SIL, LLVM, Assembly) */
        .code-view {
            flex: 1;
            min-height: 200px;
            font-size: 12px;
            line-height: 1.6;
            white-space: pre-wrap;
            word-break: break-all;
            overflow: auto;
        }

        .code-view .line {
            display: flex;
            min-height: 1.6em;
        }

        .code-view .line-number {
            width: 50px;
            text-align: right;
            padding-right: 15px;
            color: #4a4a6a;
            user-select: none;
            flex-shrink: 0;
        }

        .code-view .line-content {
            flex: 1;
            color: #c0c0d0;
        }

        /* Syntax highlighting */
        .code-view .keyword { color: #e94560; }
        .code-view .function { color: #7dd3fc; }
        .code-view .type { color: #10b981; }
        .code-view .string { color: #f59e0b; }
        .code-view .comment { color: #4a6a4a; font-style: italic; }
        .code-view .number { color: #ec4899; }
        .code-view .label { color: #8b5cf6; }
        .code-view .directive { color: #14b8a6; }
        .code-view .register { color: #f97316; }

        /* Empty state */
        .empty-state {
            display: flex;
            flex-direction: column;
            align-items: center;
            justify-content: center;
            flex: 1;
            min-height: 200px;
            color: #4a4a6a;
            text-align: center;
            padding: 40px;
        }

        .empty-state h2 { margin-bottom: 8px; color: #666; font-size: 1.1rem; }

        /* Loading */
        .loading {
            display: none;
            align-items: center;
            justify-content: center;
            gap: 10px;
            padding: 20px;
            color: #888;
        }

        .loading.active { display: flex; }

        .spinner {
            width: 20px;
            height: 20px;
            border: 2px solid #0f3460;
            border-top-color: #e94560;
            border-radius: 50%;
            animation: spin 0.8s linear infinite;
        }

        @keyframes spin { to { transform: rotate(360deg); } }

        .error-message {
            background: rgba(239, 68, 68, 0.2);
            border: 1px solid #ef4444;
            color: #fca5a5;
            padding: 10px;
            border-radius: 6px;
            font-size: 0.8rem;
            display: none;
        }

        .error-message.active { display: block; }

        /* Pipeline diagram */
        .pipeline-info {
            padding: 10px;
            background: #0a0a15;
            border-radius: 6px;
            margin-bottom: 12px;
            font-size: 0.75rem;
            line-height: 1.8;
            color: #888;
        }

        .pipeline-info .stage {
            display: inline-block;
            padding: 2px 8px;
            background: #0f3460;
            border-radius: 4px;
            color: #7dd3fc;
            margin: 0 4px;
        }

        .pipeline-info .stage.current {
            background: #e94560;
            color: #fff;
        }

        .pipeline-info .arrow {
            color: #4a4a6a;
        }
    </style>
</head>
<body>
    <div class="container">
        <div class="sidebar">
            <h1>🔬 Swift Compiler Explorer</h1>
            
            <div class="input-section">
                <label>Project or File Path</label>
                <div class="path-input">
                    <input type="text" id="pathInput" placeholder="/path/to/project">
                    <button class="btn" id="parseBtn">Parse</button>
                </div>
            </div>

            <div class="divider">or write code</div>

            <div class="code-input-section">
                <textarea id="codeInput" placeholder="// Write Swift code here...
struct Example {
    var value: Int
    
    func doubled() -> Int {
        return value * 2
    }
}"></textarea>
                <button class="btn" id="compileBtn" style="width: 100%;">Compile & Explore</button>
            </div>

            <div class="error-message" id="errorMessage"></div>

            <div class="loading" id="loadingIndicator">
                <div class="spinner"></div>
                <span>Processing...</span>
            </div>

            <div class="file-list" id="fileList"></div>

            <div class="stats" id="stats">
                Enter code or a path to explore the compilation pipeline
            </div>

            <div class="search-box">
                <input type="text" id="searchInput" placeholder="🔍 Search...">
            </div>

            <div class="controls">
                <div class="control-group">
                    <label>AST Max Depth: <span id="depthValue">20</span></label>
                    <input type="range" id="depthSlider" min="1" max="30" value="20">
                </div>
            </div>

            <div class="legend" id="legendPanel">
                <h4>Node Types (click to toggle)</h4>
                <div class="legend-grid" id="legendItems">
                    <div class="legend-item active" data-type="function">
                        <span class="legend-badge badge-function">ƒ</span>
                        <span>function</span>
                    </div>
                    <div class="legend-item active" data-type="class">
                        <span class="legend-badge badge-class">C</span>
                        <span>class</span>
                    </div>
                    <div class="legend-item active" data-type="struct">
                        <span class="legend-badge badge-struct">S</span>
                        <span>struct</span>
                    </div>
                    <div class="legend-item active" data-type="enum">
                        <span class="legend-badge badge-enum">E</span>
                        <span>enum</span>
                    </div>
                    <div class="legend-item active" data-type="protocol">
                        <span class="legend-badge badge-protocol">P</span>
                        <span>protocol</span>
                    </div>
                    <div class="legend-item active" data-type="variable">
                        <span class="legend-badge badge-variable">v</span>
                        <span>variable</span>
                    </div>
                    <div class="legend-item active" data-type="extension">
                        <span class="legend-badge badge-extension">+</span>
                        <span>extension</span>
                    </div>
                    <div class="legend-item active" data-type="import">
                        <span class="legend-badge badge-import">⬇</span>
                        <span>import</span>
                    </div>
                </div>
            </div>
        </div>

        <div class="main-content">
            <div class="tabs-bar">
                <button class="tab active" data-tab="source">Source</button>
                <button class="tab" data-tab="ast">AST<span class="tab-badge">1</span></button>
                <button class="tab" data-tab="sil-raw">SIL (Raw)<span class="tab-badge">2</span></button>
                <button class="tab" data-tab="sil">SIL (Optimized)<span class="tab-badge">3</span></button>
                <button class="tab" data-tab="llvm-ir">LLVM IR<span class="tab-badge">4</span></button>
                <button class="tab" data-tab="assembly">Assembly<span class="tab-badge">5</span></button>
            </div>

            <!-- Source Tab -->
            <div class="tab-content active" data-content="source">
                <div class="header-bar">
                    <h2>📝 Source Code</h2>
                    <span class="file-path" id="sourceFilePath">Input</span>
                </div>
                <div class="content-area">
                    <div class="pipeline-info">
                        <span class="stage current">Source</span>
                        <span class="arrow">→</span>
                        <span class="stage">Parse</span>
                        <span class="arrow">→</span>
                        <span class="stage">AST</span>
                        <span class="arrow">→</span>
                        <span class="stage">Type Check</span>
                        <span class="arrow">→</span>
                        <span class="stage">SILGen</span>
                        <span class="arrow">→</span>
                        <span class="stage">SIL Opt</span>
                        <span class="arrow">→</span>
                        <span class="stage">IRGen</span>
                        <span class="arrow">→</span>
                        <span class="stage">LLVM</span>
                        <span class="arrow">→</span>
                        <span class="stage">Assembly</span>
                    </div>
                    <div class="code-view" id="sourceView">
                        <div class="empty-state">
                            <h2>Enter Code to Explore</h2>
                            <p>Write Swift code in the sidebar or load a project</p>
                        </div>
                    </div>
                </div>
            </div>

            <!-- AST Tab -->
            <div class="tab-content" data-content="ast">
                <div class="header-bar">
                    <h2 id="astFileName">🌳 Abstract Syntax Tree</h2>
                    <span class="file-path" id="astFilePath"></span>
                    <div class="toolbar">
                        <button class="btn btn-secondary" id="expandAllBtn">Expand All</button>
                        <button class="btn btn-secondary" id="collapseAllBtn">Collapse All</button>
                        <button class="btn btn-secondary" id="copyAstBtn">Copy</button>
                    </div>
                </div>
                <div class="content-area">
                    <div class="pipeline-info">
                        <span class="stage">Source</span>
                        <span class="arrow">→</span>
                        <span class="stage current">Parse → AST</span>
                        <span class="arrow">→</span>
                        <span class="stage">Type Check</span>
                        <span class="arrow">→</span>
                        <span class="stage">SILGen</span>
                        <span class="arrow">→</span>
                        <span class="stage">...</span>
                    </div>
                    <div class="tree-view" id="treeView"></div>
                </div>
            </div>

            <!-- SIL Raw Tab -->
            <div class="tab-content" data-content="sil-raw">
                <div class="header-bar">
                    <h2>📦 SIL (Raw)</h2>
                    <span class="file-path">Swift Intermediate Language - Before Optimization</span>
                    <div class="toolbar">
                        <button class="btn btn-secondary" id="copySilRawBtn">Copy</button>
                    </div>
                </div>
                <div class="content-area">
                    <div class="pipeline-info">
                        <span class="stage">Source</span>
                        <span class="arrow">→</span>
                        <span class="stage">AST</span>
                        <span class="arrow">→</span>
                        <span class="stage">Type Check</span>
                        <span class="arrow">→</span>
                        <span class="stage current">SILGen</span>
                        <span class="arrow">→</span>
                        <span class="stage">SIL Opt</span>
                        <span class="arrow">→</span>
                        <span class="stage">...</span>
                    </div>
                    <div class="code-view" id="silRawView"></div>
                </div>
            </div>

            <!-- SIL Optimized Tab -->
            <div class="tab-content" data-content="sil">
                <div class="header-bar">
                    <h2>⚡ SIL (Optimized)</h2>
                    <span class="file-path">Swift Intermediate Language - After Optimization</span>
                    <div class="toolbar">
                        <button class="btn btn-secondary" id="copySilBtn">Copy</button>
                    </div>
                </div>
                <div class="content-area">
                    <div class="pipeline-info">
                        <span class="stage">Source</span>
                        <span class="arrow">→</span>
                        <span class="stage">AST</span>
                        <span class="arrow">→</span>
                        <span class="stage">Type Check</span>
                        <span class="arrow">→</span>
                        <span class="stage">SILGen</span>
                        <span class="arrow">→</span>
                        <span class="stage current">SIL Opt</span>
                        <span class="arrow">→</span>
                        <span class="stage">IRGen</span>
                        <span class="arrow">→</span>
                        <span class="stage">...</span>
                    </div>
                    <div class="code-view" id="silView"></div>
                </div>
            </div>

            <!-- LLVM IR Tab -->
            <div class="tab-content" data-content="llvm-ir">
                <div class="header-bar">
                    <h2>🔧 LLVM IR</h2>
                    <span class="file-path">Low-Level Virtual Machine Intermediate Representation</span>
                    <div class="toolbar">
                        <button class="btn btn-secondary" id="copyLlvmBtn">Copy</button>
                    </div>
                </div>
                <div class="content-area">
                    <div class="pipeline-info">
                        <span class="stage">...</span>
                        <span class="arrow">→</span>
                        <span class="stage">SIL</span>
                        <span class="arrow">→</span>
                        <span class="stage current">IRGen → LLVM IR</span>
                        <span class="arrow">→</span>
                        <span class="stage">LLVM Opt</span>
                        <span class="arrow">→</span>
                        <span class="stage">CodeGen</span>
                    </div>
                    <div class="code-view" id="llvmView"></div>
                </div>
            </div>

            <!-- Assembly Tab -->
            <div class="tab-content" data-content="assembly">
                <div class="header-bar">
                    <h2>🖥️ Assembly</h2>
                    <span class="file-path">Native Machine Code</span>
                    <div class="toolbar">
                        <button class="btn btn-secondary" id="copyAsmBtn">Copy</button>
                    </div>
                </div>
                <div class="content-area">
                    <div class="pipeline-info">
                        <span class="stage">...</span>
                        <span class="arrow">→</span>
                        <span class="stage">LLVM IR</span>
                        <span class="arrow">→</span>
                        <span class="stage">LLVM Opt</span>
                        <span class="arrow">→</span>
                        <span class="stage current">CodeGen → Assembly</span>
                        <span class="arrow">→</span>
                        <span class="stage">Link</span>
                    </div>
                    <div class="code-view" id="assemblyView"></div>
                </div>
            </div>
        </div>
    </div>

    <script>
        // State
        let projectData = null;
        let currentFile = null;
        let currentSource = '';
        let maxDepth = 20;
        let visibleLabelTypes = new Set(['function', 'class', 'struct', 'enum', 'protocol', 'variable', 'extension', 'import', 'typealias']);
        let searchQuery = '';
        let compilerOutputs = {};

        // DOM elements
        const pathInput = document.getElementById('pathInput');
        const parseBtn = document.getElementById('parseBtn');
        const codeInput = document.getElementById('codeInput');
        const compileBtn = document.getElementById('compileBtn');
        const fileList = document.getElementById('fileList');
        const treeView = document.getElementById('treeView');
        const sourceView = document.getElementById('sourceView');
        const stats = document.getElementById('stats');
        const searchInput = document.getElementById('searchInput');
        const depthSlider = document.getElementById('depthSlider');
        const depthValue = document.getElementById('depthValue');
        const legendItems = document.getElementById('legendItems');
        const loadingIndicator = document.getElementById('loadingIndicator');
        const errorMessage = document.getElementById('errorMessage');

        const badgeMap = {
            'function': { icon: 'ƒ', class: 'badge-function' },
            'class': { icon: 'C', class: 'badge-class' },
            'struct': { icon: 'S', class: 'badge-struct' },
            'enum': { icon: 'E', class: 'badge-enum' },
            'protocol': { icon: 'P', class: 'badge-protocol' },
            'variable': { icon: 'v', class: 'badge-variable' },
            'extension': { icon: '+', class: 'badge-extension' },
            'import': { icon: '⬇', class: 'badge-import' },
            'typealias': { icon: 'T', class: 'badge-typealias' },
            'default': { icon: '•', class: 'badge-default' }
        };

        // Tab switching
        document.querySelectorAll('.tab').forEach(tab => {
            tab.addEventListener('click', () => {
                const tabName = tab.dataset.tab;
                
                document.querySelectorAll('.tab').forEach(t => t.classList.remove('active'));
                document.querySelectorAll('.tab-content').forEach(c => c.classList.remove('active'));
                
                tab.classList.add('active');
                document.querySelector(`.tab-content[data-content="${tabName}"]`).classList.add('active');

                // Show/hide legend based on tab
                document.getElementById('legendPanel').style.display = 
                    tabName === 'ast' ? 'block' : 'none';
            });
        });

        // Parse path
        parseBtn.addEventListener('click', parsePath);
        pathInput.addEventListener('keypress', (e) => { if (e.key === 'Enter') parsePath(); });

        async function parsePath() {
            const path = pathInput.value.trim();
            if (!path) return;

            showLoading(true);
            hideError();

            try {
                const response = await fetch('/api/parse', {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({ path })
                });

                if (!response.ok) {
                    const error = await response.json();
                    throw new Error(error.reason || 'Failed to parse');
                }

                projectData = await response.json();
                renderFileList();
                updateStats();

                if (projectData.files?.length > 0) {
                    selectFile(0);
                }
            } catch (err) {
                showError(err.message);
            } finally {
                showLoading(false);
            }
        }

        // Compile code
        compileBtn.addEventListener('click', compileCode);

        async function compileCode() {
            const source = codeInput.value.trim();
            if (!source) {
                showError('Please enter some Swift code first');
                return;
            }

            currentSource = source;
            showLoading(true);
            hideError();

            try {
                // Parse AST
                console.log('Parsing AST...');
                const astResponse = await fetch('/api/parse-source', {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({ source, fileName: 'input.swift' })
                });

                if (!astResponse.ok) {
                    const errData = await astResponse.json().catch(() => ({}));
                    throw new Error(errData.reason || 'Failed to parse AST');
                }

                const fileAST = await astResponse.json();
                console.log('AST parsed:', fileAST);
                
                projectData = {
                    projectPath: 'Code Input',
                    generatedAt: new Date().toISOString(),
                    totalFiles: 1,
                    files: [fileAST]
                };

                renderFileList();
                updateStats();
                selectFile(0);

                // Render source
                renderSourceCode(source);

                // Fetch all compiler stages in parallel
                console.log('Fetching compiler stages...');
                const stages = ['sil-raw', 'sil', 'llvm-ir', 'assembly'];
                
                for (const stage of stages) {
                    try {
                        console.log(`Fetching ${stage}...`);
                        const response = await fetch('/api/compile-stage', {
                            method: 'POST',
                            headers: { 'Content-Type': 'application/json' },
                            body: JSON.stringify({ source, stage })
                        });
                        
                        const result = await response.json();
                        console.log(`${stage} result:`, result);
                        
                        compilerOutputs[stage] = result;
                        renderCompilerOutput(stage, result);
                    } catch (stageErr) {
                        console.error(`Error fetching ${stage}:`, stageErr);
                        compilerOutputs[stage] = { 
                            success: false, 
                            error: stageErr.message,
                            output: '' 
                        };
                        renderCompilerOutput(stage, compilerOutputs[stage]);
                    }
                }

            } catch (err) {
                console.error('Compile error:', err);
                showError(err.message);
            } finally {
                showLoading(false);
            }
        }

        function renderSourceCode(source) {
            const lines = source.split('\n');
            let html = '';
            
            lines.forEach((line, i) => {
                const highlighted = highlightSwift(escapeHtml(line));
                html += `<div class="line"><span class="line-number">${i + 1}</span><span class="line-content">${highlighted}</span></div>`;
            });
            
            sourceView.innerHTML = html;
        }

        function renderCompilerOutput(stage, result) {
            const viewId = {
                'sil-raw': 'silRawView',
                'sil': 'silView',
                'llvm-ir': 'llvmView',
                'assembly': 'assemblyView'
            }[stage];

            const view = document.getElementById(viewId);
            if (!view) {
                console.error(`View not found for stage: ${stage}`);
                return;
            }
            
            if (!result) {
                view.innerHTML = `<div class="empty-state"><h2>No data</h2><p>No output received for this stage</p></div>`;
                return;
            }
            
            if (!result.success) {
                const errorMsg = result.error || 'Compilation failed';
                view.innerHTML = `<div style="padding: 20px;"><div class="error-message active" style="display: block; white-space: pre-wrap;">${escapeHtml(errorMsg)}</div></div>`;
                return;
            }
            
            if (!result.output || result.output.trim() === '') {
                view.innerHTML = `<div class="empty-state"><h2>Empty output</h2><p>The compiler produced no output for this stage</p></div>`;
                return;
            }

            const lines = result.output.split('\n');
            let html = '';
            
            lines.forEach((line, i) => {
                let highlighted;
                if (stage === 'assembly') {
                    highlighted = highlightAssembly(escapeHtml(line));
                } else if (stage === 'llvm-ir') {
                    highlighted = highlightLLVM(escapeHtml(line));
                } else {
                    highlighted = highlightSIL(escapeHtml(line));
                }
                html += `<div class="line"><span class="line-number">${i + 1}</span><span class="line-content">${highlighted || '&nbsp;'}</span></div>`;
            });
            
            view.innerHTML = html;
        }

        // Syntax highlighting functions
        function escapeHtml(text) {
            return text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
        }

        function highlightSwift(line) {
            // Keywords
            line = line.replace(/\b(func|var|let|struct|class|enum|protocol|extension|import|return|if|else|guard|switch|case|default|for|while|in|where|throws|throw|try|catch|async|await|actor|some|any|init|deinit|self|Self|true|false|nil|static|private|public|internal|fileprivate|open|final|override|mutating|inout|weak|unowned|lazy)\b/g, '<span class="keyword">$1</span>');
            // Types
            line = line.replace(/\b([A-Z][A-Za-z0-9]*)\b/g, '<span class="type">$1</span>');
            // Strings
            line = line.replace(/"([^"]*)"/g, '<span class="string">"$1"</span>');
            // Comments
            line = line.replace(/(\/\/.*)$/g, '<span class="comment">$1</span>');
            // Numbers
            line = line.replace(/\b(\d+)\b/g, '<span class="number">$1</span>');
            return line;
        }

        function highlightSIL(line) {
            // SIL keywords
            line = line.replace(/\b(sil|sil_stage|import|func|bb\d+|cond_br|br|return|apply|partial_apply|struct|tuple|load|store|alloc_stack|dealloc_stack|debug_value|struct_extract|tuple_extract|enum|switch_enum|unreachable|strong_retain|strong_release|copy_value|destroy_value|begin_access|end_access|function_ref|class_method|witness_method|metatype)\b/g, '<span class="keyword">$1</span>');
            // Labels
            line = line.replace(/^(\s*)(bb\d+)(\(|:)/g, '$1<span class="label">$2</span>$3');
            // Functions
            line = line.replace(/@(\$[A-Za-z0-9_$]+|[A-Za-z_][A-Za-z0-9_]*)/g, '@<span class="function">$1</span>');
            // Types
            line = line.replace(/\$([A-Za-z_*][A-Za-z0-9_*<>,\s]*)/g, '$<span class="type">$1</span>');
            // Comments
            line = line.replace(/(\/\/.*)$/g, '<span class="comment">$1</span>');
            return line;
        }

        function highlightLLVM(line) {
            // LLVM keywords
            line = line.replace(/\b(define|declare|call|ret|br|switch|phi|load|store|alloca|getelementptr|bitcast|icmp|add|sub|mul|fadd|fsub|fmul|and|or|xor|shl|lshr|ashr|eq|ne|slt|sgt|sle|sge|void|i\d+|float|double|ptr|label|align|nonnull|dereferenceable|noalias|nocapture|readonly|writeonly|swiftself|swifterror|target|datalayout|triple|attributes|unnamed_addr|local_unnamed_addr)\b/g, '<span class="keyword">$1</span>');
            // Labels
            line = line.replace(/^([A-Za-z_][A-Za-z0-9_.]*):/g, '<span class="label">$1</span>:');
            // Functions
            line = line.replace(/@([A-Za-z_$"][A-Za-z0-9_$"]*)/g, '@<span class="function">$1</span>');
            // Registers
            line = line.replace(/%([A-Za-z0-9_.]+)/g, '%<span class="register">$1</span>');
            // Comments
            line = line.replace(/(;.*)$/g, '<span class="comment">$1</span>');
            // Numbers
            line = line.replace(/\b(\d+)\b/g, '<span class="number">$1</span>');
            return line;
        }

        function highlightAssembly(line) {
            // Directives
            line = line.replace(/^(\s*\.[a-z_]+)/g, '<span class="directive">$1</span>');
            // Labels
            line = line.replace(/^(_[A-Za-z0-9_$]+):/g, '<span class="label">$1</span>:');
            line = line.replace(/^(L[A-Za-z0-9_]+):/g, '<span class="label">$1</span>:');
            // Instructions
            line = line.replace(/\b(mov|add|sub|mul|div|and|or|xor|cmp|jmp|je|jne|jl|jg|jle|jge|call|ret|push|pop|lea|test|shl|shr|sar|imul|idiv|nop|bl|blr|str|ldr|stp|ldp|adrp|b|cbz|cbnz|tbz|tbnz|subs|adds|cset|csel|orr|eor|lsl|lsr|asr|sbfx|ubfx|bfi|bfxil|madd|msub|sdiv|udiv|fmov|fadd|fsub|fmul|fdiv|fcmp|fcvt|scvtf|ucvtf|fcvtzs|fcvtzu)\b/gi, '<span class="keyword">$1</span>');
            // Registers
            line = line.replace(/\b(x\d+|w\d+|sp|lr|fp|pc|xzr|wzr|d\d+|s\d+|q\d+|v\d+|rax|rbx|rcx|rdx|rsi|rdi|rsp|rbp|r\d+|eax|ebx|ecx|edx|esi|edi|esp|ebp)\b/gi, '<span class="register">$1</span>');
            // Comments
            line = line.replace(/(;.*)$/g, '<span class="comment">$1</span>');
            line = line.replace(/(\/\/.*)$/g, '<span class="comment">$1</span>');
            // Numbers
            line = line.replace(/#(\d+)/g, '#<span class="number">$1</span>');
            line = line.replace(/\$(\d+)/g, '$<span class="number">$1</span>');
            return line;
        }

        function showLoading(show) {
            loadingIndicator.classList.toggle('active', show);
            parseBtn.disabled = show;
            compileBtn.disabled = show;
        }

        function showError(message) {
            errorMessage.textContent = message;
            errorMessage.classList.add('active');
        }

        function hideError() {
            errorMessage.classList.remove('active');
        }

        function renderFileList() {
            fileList.innerHTML = '';
            if (!projectData?.files) return;
            
            projectData.files.forEach((file, index) => {
                const item = document.createElement('div');
                item.className = 'file-item';
                item.innerHTML = `<span>📄</span><span class="file-name" title="${file.filePath}">${file.fileName}</span>`;
                item.addEventListener('click', () => selectFile(index));
                fileList.appendChild(item);
            });
        }

        function selectFile(index) {
            currentFile = projectData.files[index];
            
            document.querySelectorAll('.file-item').forEach((item, i) => {
                item.classList.toggle('active', i === index);
            });
            
            document.getElementById('astFileName').textContent = '🌳 ' + currentFile.fileName;
            document.getElementById('astFilePath').textContent = currentFile.filePath;
            
            renderTree();
        }

        function updateStats() {
            if (!projectData) {
                stats.innerHTML = 'Enter code or a path to explore';
                return;
            }
            
            let totalNodes = 0;
            projectData.files.forEach(file => { totalNodes += countNodes(file.ast); });
            
            stats.innerHTML = `<span>${projectData.totalFiles}</span> file(s)<br><span>${totalNodes.toLocaleString()}</span> AST nodes`;
        }

        function countNodes(node) {
            if (!node) return 0;
            let count = 1;
            if (node.children) node.children.forEach(c => { count += countNodes(c); });
            return count;
        }

        function renderTree() {
            if (!currentFile) return;
            treeView.innerHTML = '';
            const fragment = document.createDocumentFragment();
            renderNode(currentFile.ast, '', true, 0, fragment);
            treeView.appendChild(fragment);
            if (searchQuery) applySearch();
        }

        function renderNode(node, prefix, isLast, depth, container) {
            if (depth > maxDepth) return;
            
            const line = document.createElement('div');
            line.className = 'tree-line';
            line.dataset.kind = node.kind;
            line.dataset.name = node.name || '';
            line.dataset.type = node.nodeType || 'default';
            
            const hasChildren = node.children?.length > 0;
            const badge = badgeMap[node.nodeType] || badgeMap.default;
            
            let content = `<span class="tree-indent">${prefix}${isLast ? '└── ' : '├── '}</span>`;
            content += hasChildren 
                ? `<span class="tree-toggle" onclick="toggleNode(this)">▼</span>`
                : `<span class="tree-toggle"></span>`;
            content += `<span class="tree-badge ${badge.class}">${badge.icon}</span>`;
            content += `<span class="tree-kind">${node.kind}</span>`;
            
            if (node.name && visibleLabelTypes.has(node.nodeType || 'default')) {
                content += `<span class="tree-name">'${node.name}'</span>`;
            }
            
            content += `<span class="tree-location">[${node.startLine}:${node.startColumn}]</span>`;
            
            line.innerHTML = content;
            container.appendChild(line);
            
            if (hasChildren) {
                const childContainer = document.createElement('div');
                childContainer.className = 'tree-children';
                const newPrefix = prefix + (isLast ? '    ' : '│   ');
                
                node.children.forEach((child, index) => {
                    renderNode(child, newPrefix, index === node.children.length - 1, depth + 1, childContainer);
                });
                
                container.appendChild(childContainer);
            }
        }

        function toggleNode(toggleEl) {
            const line = toggleEl.closest('.tree-line');
            const children = line.nextElementSibling;
            
            if (children?.classList.contains('tree-children')) {
                const isCollapsed = children.style.display === 'none';
                children.style.display = isCollapsed ? 'block' : 'none';
                toggleEl.textContent = isCollapsed ? '▼' : '▶';
            }
        }

        // Toolbar buttons
        document.getElementById('expandAllBtn').addEventListener('click', () => {
            document.querySelectorAll('.tree-children').forEach(el => el.style.display = 'block');
            document.querySelectorAll('.tree-toggle').forEach(el => { if (el.textContent) el.textContent = '▼'; });
        });

        document.getElementById('collapseAllBtn').addEventListener('click', () => {
            document.querySelectorAll('.tree-children').forEach(el => el.style.display = 'none');
            document.querySelectorAll('.tree-toggle').forEach(el => { if (el.textContent) el.textContent = '▶'; });
        });

        document.getElementById('copyAstBtn').addEventListener('click', () => {
            if (!currentFile) return;
            const text = generateTextTree(currentFile.ast, '', true, 0);
            navigator.clipboard.writeText(`📄 ${currentFile.fileName}\n${text}`);
        });

        document.getElementById('copySilRawBtn')?.addEventListener('click', () => {
            if (compilerOutputs['sil-raw']?.output) navigator.clipboard.writeText(compilerOutputs['sil-raw'].output);
        });

        document.getElementById('copySilBtn')?.addEventListener('click', () => {
            if (compilerOutputs['sil']?.output) navigator.clipboard.writeText(compilerOutputs['sil'].output);
        });

        document.getElementById('copyLlvmBtn')?.addEventListener('click', () => {
            if (compilerOutputs['llvm-ir']?.output) navigator.clipboard.writeText(compilerOutputs['llvm-ir'].output);
        });

        document.getElementById('copyAsmBtn')?.addEventListener('click', () => {
            if (compilerOutputs['assembly']?.output) navigator.clipboard.writeText(compilerOutputs['assembly'].output);
        });

        function generateTextTree(node, prefix, isLast, depth) {
            if (depth > maxDepth) return '';
            const badge = badgeMap[node.nodeType] || badgeMap.default;
            let line = `${prefix}${isLast ? '└── ' : '├── '}[${badge.icon}] ${node.kind}`;
            if (node.name) line += ` '${node.name}'`;
            line += ` [${node.startLine}:${node.startColumn}]\n`;
            
            if (node.children) {
                const newPrefix = prefix + (isLast ? '    ' : '│   ');
                node.children.forEach((child, index) => {
                    line += generateTextTree(child, newPrefix, index === node.children.length - 1, depth + 1);
                });
            }
            return line;
        }

        // Search
        searchInput.addEventListener('input', (e) => {
            searchQuery = e.target.value.toLowerCase();
            applySearch();
        });

        function applySearch() {
            document.querySelectorAll('.tree-line').forEach(line => {
                const kind = line.dataset.kind.toLowerCase();
                const name = line.dataset.name.toLowerCase();
                
                if (searchQuery && (kind.includes(searchQuery) || name.includes(searchQuery))) {
                    line.classList.add('highlighted');
                    let parent = line.parentElement;
                    while (parent) {
                        if (parent.classList?.contains('tree-children')) {
                            parent.style.display = 'block';
                            const prev = parent.previousElementSibling;
                            if (prev) {
                                const toggle = prev.querySelector('.tree-toggle');
                                if (toggle?.textContent) toggle.textContent = '▼';
                            }
                        }
                        parent = parent.parentElement;
                    }
                } else {
                    line.classList.remove('highlighted');
                }
            });
        }

        // Depth slider
        depthSlider.addEventListener('input', (e) => {
            maxDepth = parseInt(e.target.value);
            depthValue.textContent = maxDepth;
            if (currentFile) renderTree();
        });

        // Legend
        legendItems.querySelectorAll('.legend-item').forEach(item => {
            const type = item.dataset.type;
            
            item.addEventListener('click', () => {
                if (visibleLabelTypes.has(type)) {
                    visibleLabelTypes.delete(type);
                    item.classList.remove('active');
                } else {
                    visibleLabelTypes.add(type);
                    item.classList.add('active');
                }
                
                document.querySelectorAll('.tree-line').forEach(line => {
                    const nodeType = line.dataset.type;
                    const nameEl = line.querySelector('.tree-name');
                    if (nameEl) {
                        nameEl.style.display = visibleLabelTypes.has(nodeType) ? 'inline' : 'none';
                    }
                });
            });
        });

        // Initialize with hidden legend (shown only on AST tab)
        document.getElementById('legendPanel').style.display = 'none';
    </script>
</body>
</html>
"""###

// MARK: - Server Setup

func configureRoutes(_ app: Application) throws {
    // Serve the HTML UI
    app.get { req in
        Response(
            status: .ok,
            headers: ["Content-Type": "text/html"],
            body: .init(string: htmlTemplate)
        )
    }
    
    // Parse a path (file or directory)
    app.post("api", "parse") { req -> ProjectAST in
        let parseRequest = try req.content.decode(ParseRequest.self)
        let path = (parseRequest.path as NSString).expandingTildeInPath
        
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory) else {
            throw Abort(.notFound, reason: "Path does not exist: \(path)")
        }
        
        var fileASTs: [FileAST] = []
        
        if isDirectory.boolValue {
            let swiftFiles = try findSwiftFiles(in: path)
            
            guard !swiftFiles.isEmpty else {
                throw Abort(.notFound, reason: "No Swift files found in directory")
            }
            
            for filePath in swiftFiles {
                do {
                    let fileAST = try parseSwiftFile(at: filePath)
                    fileASTs.append(fileAST)
                } catch {
                    req.logger.warning("Failed to parse \(filePath): \(error)")
                }
            }
        } else if path.hasSuffix(".swift") {
            let fileAST = try parseSwiftFile(at: path)
            fileASTs.append(fileAST)
        } else {
            throw Abort(.badRequest, reason: "Path must be a directory or a .swift file")
        }
        
        let dateFormatter = ISO8601DateFormatter()
        return ProjectAST(
            projectPath: path,
            generatedAt: dateFormatter.string(from: Date()),
            totalFiles: fileASTs.count,
            files: fileASTs
        )
    }
    
    // Parse source code directly
    app.post("api", "parse-source") { req -> FileAST in
        let parseRequest = try req.content.decode(ParseSourceRequest.self)
        let fileName = parseRequest.fileName ?? "Untitled.swift"
        return parseSwiftSource(parseRequest.source, fileName: fileName)
    }
    
    // Compile to different stages
    app.post("api", "compile-stage") { req async throws -> CompilerStageResponse in
        let request = try req.content.decode(CompilerStageRequest.self)
        return try await runSwiftCompiler(source: request.source, stage: request.stage)
    }
}

// MARK: - Main

@main
struct SwiftASTExplorer {
    static func main() async throws {
        var env = try Environment.detect()
        try LoggingSystem.bootstrap(from: &env)
        
        let app = Application(env)
        defer { app.shutdown() }
        
        app.http.server.configuration.hostname = "127.0.0.1"
        app.http.server.configuration.port = 8080
        
        try configureRoutes(app)
        
        print("""
        
        🔬 Swift Compiler Explorer
        ────────────────────────────────────
        Server running at: http://127.0.0.1:8080
        
        Open this URL in your browser to explore the Swift compilation pipeline!
        
        Tabs:
          • Source    - Your Swift code
          • AST       - Abstract Syntax Tree (parsing)
          • SIL (Raw) - Swift Intermediate Language (before optimization)
          • SIL (Opt) - Swift Intermediate Language (after optimization)
          • LLVM IR   - LLVM Intermediate Representation
          • Assembly  - Native machine code
        
        Press Ctrl+C to stop the server.
        
        """)
        
        try await app.execute()
    }
}
