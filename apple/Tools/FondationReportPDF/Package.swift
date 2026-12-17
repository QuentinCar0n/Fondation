// swift-tools-version: 6.0
import PackageDescription

// `fondation-report-pdf <report.html> <report.pdf>`: renders an automation fix report to PDF
// locally (WKWebView createPDF, A4 pages merged with PDFKit). Used by fondationd
// (crates/fondation-remote/src/automations_glue.rs); no network, no external service.
let package = Package(
    name: "FondationReportPDF",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "fondation-report-pdf", targets: ["FondationReportPDF"])],
    targets: [
        .executableTarget(name: "FondationReportPDF", path: "Sources/FondationReportPDF")
    ]
)
