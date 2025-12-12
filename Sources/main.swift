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

// MARK: - Server Setup

func configureRoutes(_ app: Application) throws {
    // Serve static files from Public directory
    let publicPath = app.directory.workingDirectory + "Public"
    app.middleware.use(FileMiddleware(publicDirectory: publicPath))
    
    // Serve index.html for root path
    app.get { req -> Response in
        let indexPath = publicPath + "/index.html"
        guard FileManager.default.fileExists(atPath: indexPath) else {
            throw Abort(.notFound, reason: "index.html not found")
        }
        let indexContent = try String(contentsOfFile: indexPath, encoding: .utf8)
        return Response(
            status: .ok,
            headers: ["Content-Type": "text/html; charset=utf-8"],
            body: .init(string: indexContent)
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
