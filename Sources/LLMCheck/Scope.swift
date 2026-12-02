import Foundation
public import SwiftSyntax

/// A set of files to check: part of a codebase, or files made in memory.
///
/// ```swift
/// codebase.productionCode.in("Packages/Features").excluding("DocumentFeature").calls(named: "apply")
/// ```
///
/// Scopes are values: narrowing one returns a new scope. Reading ``files`` parses what is not cached yet, on every
/// core.
public struct Scope: Sendable {
  enum Kind: Sendable { case production, test, all }

  private enum Base: Sendable {
    case codebase(Codebase, Kind)
    case files([SourceFile])
  }

  private let base: Base
  /// Each group narrows the scope: a file must match one pattern of every group.
  private var inclusions: [[String]] = []
  private var exclusions: [String] = []
  /// Each group narrows the scope: a file's text must contain one string of every group.
  private var texts: [[String]] = []

  init(codebase: Codebase, kind: Kind) {
    base = .codebase(codebase, kind)
  }

  /// A scope over in-memory files, for testing rules.
  public init(files: [SourceFile]) {
    base = .files(files)
  }

  /// Only the files that match one of `patterns`, read like ``excluding(_:)-(String...)`` and `excludes`: a name
  /// matches any folder or file (`in("Models")`), a path with a slash matches from the root (`in("Packages/Foo")`,
  /// `in("/Sources")` for the top-level folder only), and `*` is a wildcard. Chained calls narrow further.
  public func `in`(_ patterns: String...) -> Scope { self.in(patterns) }

  public func `in`(_ patterns: [String]) -> Scope {
    var scope = self
    scope.inclusions.append(patterns)
    return scope
  }

  /// Without the files that match any of `patterns`: a name matches any folder or file, a path with a slash matches
  /// from the root, and `*` is a wildcard. See ``in(_:)-(String...)``.
  public func excluding(_ patterns: String...) -> Scope { excluding(patterns) }

  public func excluding(_ patterns: [String]) -> Scope {
    var scope = self
    scope.exclusions += patterns
    return scope
  }

  /// Only the files whose text contains one of `texts`, checked on the raw text before parsing, so files that
  /// cannot match are never parsed. ``calls(named:)`` and ``references(to:)-(String...)`` do this for you.
  ///
  /// ```swift
  /// codebase.productionCode.containing("@Reducer").structs.withAttribute("Reducer")
  /// ```
  public func containing(_ texts: String...) -> Scope { containing(texts) }

  public func containing(_ texts: [String]) -> Scope {
    var scope = self
    scope.texts.append(texts)
    return scope
  }

  /// The paths in the scope, relative to the root, sorted.
  public var relativePaths: [String] {
    switch base {
    case .codebase(let codebase, let kind):
      let paths = codebase.relativePaths.filter { path in
        switch kind {
        case .production: !codebase.configuration.isTestCode(path) && includes(path)
        case .test: codebase.configuration.isTestCode(path) && includes(path)
        case .all: includes(path)
        }
      }
      guard !texts.isEmpty else { return paths }
      let texts = texts
      let kept = concurrentMap(paths) { path in
        Self.contains(ParseCache.text(root: codebase.root, relativePath: path) ?? "", texts)
      }
      return zip(paths, kept).filter(\.1).map(\.0)
    case .files(let files):
      return files.filter { includes($0.relativePath) && Self.contains($0.source, texts) }.map(\.relativePath)
    }
  }

  /// The parsed files, sorted by path.
  public var files: [SourceFile] {
    switch base {
    case .codebase(let codebase, _):
      return concurrentMap(relativePaths) { codebase.file($0) }.compactMap { $0 }
    case .files(let files):
      return files.filter { includes($0.relativePath) && Self.contains($0.source, texts) }
    }
  }

  private static func contains(_ source: String, _ texts: [[String]]) -> Bool {
    texts.allSatisfy { group in group.contains { TextSearch.contains(source, $0) } }
  }

  private func includes(_ path: String) -> Bool {
    inclusions.allSatisfy { group in group.contains { PathPattern.matches($0, path) } }
      && !exclusions.contains { PathPattern.matches($0, path) }
  }

  // MARK: Declarations

  /// The top-level declarations of every file, built on every core.
  public var topLevelDeclarations: [Declaration] { Array(concurrentMap(files) { $0.declarations }.joined()) }

  /// Every declaration, nested ones included, depth first.
  public var declarations: [Declaration] { topLevelDeclarations.flatMap { [$0] + $0.descendants } }

  /// Every declaration of a kind, nested ones included.
  public func declarations(_ kind: Declaration.Kind) -> [Declaration] { declarations.ofKind(kind) }

  public var structs: [Declaration] { declarations(.struct) }
  public var classes: [Declaration] { declarations(.class) }
  public var enums: [Declaration] { declarations(.enum) }
  public var actors: [Declaration] { declarations(.actor) }
  public var protocols: [Declaration] { declarations(.protocol) }
  public var extensions: [Declaration] { declarations(.extension) }
  public var functions: [Declaration] { declarations(.function) }
  public var variables: [Declaration] { declarations(.variable) }

  // MARK: Nodes

  /// Every node of a type in the scope, anywhere in a file, in file and source order.
  ///
  /// ```swift
  /// scope.nodes(of: ForceUnwrapExprSyntax.self)
  /// scope.nodes(of: FunctionCallExprSyntax.self) { $0.node.calledName == "fatalError" }
  /// ```
  public func nodes<Node: SyntaxProtocol>(of type: Node.Type) -> [Match<Node>] {
    let perFile = concurrentMap(files) { file in file.nodes(of: Node.self).map { Match(node: $0, file: file) } }
    return Array(perFile.joined())
  }

  /// The nodes of a type that satisfy `predicate`.
  public func nodes<Node: SyntaxProtocol>(
    of type: Node.Type,
    where predicate: (Match<Node>) throws -> Bool
  ) rethrows -> [Match<Node>] {
    try nodes(of: type).filter(predicate)
  }

  /// Calls whose called name (``SwiftSyntax/FunctionCallExprSyntax/calledName``) is one of `names`: `print(x)`,
  /// `edit.apply(to:)`, `await withKnownIssue { }`, wherever they are.
  public func calls(named names: String...) -> [Match<FunctionCallExprSyntax>] { calls(named: Set(names)) }

  /// ``calls(named:)-(String...)`` for a list built at run time: `scope.calls(named: accessNames)`.
  public func calls(named names: Set<String>) -> [Match<FunctionCallExprSyntax>] {
    containing(Array(names)).nodes(of: FunctionCallExprSyntax.self) { $0.node.calledName.map(names.contains) ?? false }
  }

  /// Code that names one of `names`: an expression (`URLSession.shared`, `.init`'s `Foo`) or a type (`let x: Foo`,
  /// `Foundation.Foo`). Comments and string literals never match.
  public func references(to names: String...) -> [Match<Syntax>] { references(to: Set(names)) }

  public func references(to names: Set<String>) -> [Match<Syntax>] {
    let perFile = concurrentMap(containing(Array(names)).files) { file in
      file.indexNodes([
        NodeQuery(DeclReferenceExprSyntax.self), NodeQuery(IdentifierTypeSyntax.self), NodeQuery(MemberTypeSyntax.self),
      ])
      let expressions = file.nodes(of: DeclReferenceExprSyntax.self)
        .filter { names.contains($0.baseName.text) }.map(Syntax.init)
      let types = file.nodes(of: IdentifierTypeSyntax.self)
        .filter { names.contains($0.name.text) }.map(Syntax.init)
      let memberTypes = file.nodes(of: MemberTypeSyntax.self)
        .filter { names.contains($0.name.text) }.map(Syntax.init)
      return (expressions + types + memberTypes)
        .sorted { $0.position < $1.position }
        .map { Match(node: $0, file: file) }
    }
    return Array(perFile.joined())
  }

  /// The top-level statements of each file that are not compiled only under `condition`: everything but an `#if`
  /// with no `#elseif` or `#else` whose condition is `condition` or an `&&` of it with others. For rules such as
  /// "every file in `Sources/KeychainLive` is wrapped in `#if canImport(Security)`": an unguarded file is reported at
  /// each statement, a guarded one at whatever sits beside the guard. Comments are trivia, so they never match.
  ///
  /// ```swift
  /// expectNone(live.topLevelStatements(notUnder: "canImport(Security)"), rule: .liveCodeIsGuarded)
  /// ```
  ///
  /// `condition` is compared as written, ignoring whitespace: `targetEnvironment(simulator)`, `DEBUG`.
  public func topLevelStatements(notUnder condition: String) -> [Match<CodeBlockItemSyntax>] {
    let wanted = Self.withoutWhitespace(condition)
    let perFile = concurrentMap(files) { file in
      file.syntax.statements.filter { statement in
        guard let ifConfig = statement.item.as(IfConfigDeclSyntax.self), ifConfig.clauses.count == 1,
          let written = ifConfig.clauses.first?.condition
        else { return true }
        return !Self.conjuncts(of: written).contains { Self.withoutWhitespace($0.trimmedDescription) == wanted }
      }
      .map { Match(node: $0, file: file) }
    }
    return Array(perFile.joined())
  }

  /// `a`, `b` and `c` for `a && b && c`, which the parser leaves as an unfolded sequence; the condition itself
  /// otherwise.
  private static func conjuncts(of condition: ExprSyntax) -> [ExprSyntax] {
    guard let sequence = condition.as(SequenceExprSyntax.self) else { return [condition] }
    let elements = Array(sequence.elements)
    let operators = elements.enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
    guard operators.allSatisfy({ $0.as(BinaryOperatorExprSyntax.self)?.operator.text == "&&" }) else {
      return [condition]
    }
    return elements.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
  }

  private static func withoutWhitespace(_ text: String) -> String { text.filter { !$0.isWhitespace } }

  /// Every `import` in the scope, wherever it is, `#if` blocks included.
  public var imports: [Match<ImportDeclSyntax>] {
    containing("import").nodes(of: ImportDeclSyntax.self)
  }

  /// The imports of one of `modules`: `Foundation` matches `import Foundation` and `import struct Foundation.URL`.
  public func imports(of modules: String...) -> [Match<ImportDeclSyntax>] { imports(of: Set(modules)) }

  public func imports(of modules: Set<String>) -> [Match<ImportDeclSyntax>] {
    containing(Array(modules)).imports.filter { modules.contains($0.node.moduleName) }
  }
}

extension ImportDeclSyntax {
  /// `Foundation` in `import Foundation`, `@preconcurrency import Foundation` and `import struct Foundation.URL`.
  public var moduleName: String { path.first?.name.text ?? "" }
}

extension FunctionCallExprSyntax {
  /// `print` in `print(x)`, `apply` in `edit.apply(to: &doc)`, `init` in `.init()`, `Foo` in `Foo<Bar>()`.
  public var calledName: String? {
    var callee = calledExpression
    if let specialized = callee.as(GenericSpecializationExprSyntax.self) { callee = specialized.expression }
    if let member = callee.as(MemberAccessExprSyntax.self) { return member.declName.baseName.text }
    if let reference = callee.as(DeclReferenceExprSyntax.self) { return reference.baseName.text }
    return nil
  }

  /// `edit` in `edit.apply(to:)`; nil for a free call like `print(x)` or an implicit member like `.init()`.
  public var receiver: ExprSyntax? {
    calledExpression.as(MemberAccessExprSyntax.self)?.base
  }

  /// The argument with this label: `database: db` for `argument(labeled: "database")` in `load(r, database: db)`.
  /// Nil when no argument has it. Unlabeled arguments and trailing closures never match.
  public func argument(labeled label: String) -> LabeledExprSyntax? {
    arguments.first { $0.label?.text == label }
  }

  /// A closure is passed, as a trailing closure (`db.read { }`) or as an argument (`db.read(work: { })`).
  public var passesClosure: Bool {
    trailingClosure != nil || !additionalTrailingClosures.isEmpty
      || arguments.contains { $0.expression.is(ClosureExprSyntax.self) }
  }
}

extension SyntaxProtocol {
  /// Whether this node is under an `await` in its own expression: `try await f()`, `(try? await f()) ?? []`,
  /// `let x = await f()`. The search stops at the enclosing statement, closure or declaration, so being somewhere in an
  /// async function, or in an awaited call's closure, does not count: in `await g { f() }`, `f()` is not awaited.
  public var isAwaited: Bool {
    var current = Syntax(self).parent
    while let node = current {
      if node.is(AwaitExprSyntax.self) { return true }
      if node.is(CodeBlockItemSyntax.self) || node.is(ClosureExprSyntax.self) || node.is(MemberBlockItemSyntax.self)
        || node.is(AccessorBlockSyntax.self)
      {
        return false
      }
      current = node.parent
    }
    return false
  }

  /// The `#if`, `#elseif` and `#else` clauses this node is compiled under, innermost first. For the `import` in
  /// `#if os(Linux) … #else import Foundation #endif`, one clause: the `#else`, whose ``ifCondition`` is `os(Linux)`.
  public var enclosingIfConfigClauses: [IfConfigClauseSyntax] {
    sequence(first: Syntax(self), next: { $0.parent }).compactMap { $0.as(IfConfigClauseSyntax.self) }
  }
}

extension IfConfigClauseSyntax {
  /// The condition of the `#if` that opens this clause's block, as written: `canImport(FoundationEssentials)` for
  /// both clauses of `#if canImport(FoundationEssentials) … #else … #endif`. Read it with ``isElse`` to tell where a
  /// fallback is.
  public var ifCondition: String? {
    parent?.as(IfConfigClauseListSyntax.self)?.first?.condition?.trimmedDescription
  }

  /// Whether this is the `#else` clause.
  public var isElse: Bool { poundKeyword.tokenKind == .poundElse }
}

/// Whether a file's text contains a string, for the filters that run before parsing.
enum TextSearch {
  /// A byte search for an ASCII `text`, which is many times faster than `String.contains`. It can only find more files
  /// than `String.contains` (`e` in a decomposed `é`), never fewer, so a filter that saves parsing stays safe.
  static func contains(_ source: String, _ text: String) -> Bool {
    guard !text.isEmpty else { return true }
    guard text.utf8.allSatisfy({ $0 < 0x80 }) else { return source.contains(text) }
    var source = source
    var text = text
    // unsafe (SE-0458): `memmem` reads `haystack.count` bytes from `start` and `needle.count` from `pattern`. Both
    // buffers come from `withUTF8`, which keeps them alive and contiguous for the closure, and no pointer escapes it.
    // A safe `Span` search would need `String.utf8Span`, which ships only with the OS 26 standard library.
    return source.withUTF8 { haystack in
      text.withUTF8 { needle in
        guard let start = haystack.baseAddress, let pattern = needle.baseAddress else { return false }
        return unsafe memmem(start, haystack.count, pattern, needle.count) != nil
      }
    }
  }
}
