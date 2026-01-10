//
//  ContentView.swift
//  ImageEdit
//
//  Created by Morgan Schweers on 8/21/25.
//

import SwiftUI
import PhotosUI
import Photos   // for saving to Photos

// MARK: - Constants
private enum Constants {
    /// Field names for multipart form data
    enum FormFields {
        static let prompt = "prompt"
        static let numInferenceSteps = "num_inference_steps"
        static let trueCfgScale = "true_cfg_scale"
        static let seed = "seed"
        static let negativePrompt = "negative_prompt"
    }
    
    /// Image file field names (max 3 images: 1 required + 2 optional)
    enum ImageFields {
        static let primary = "file"
        static let secondary = "file2"
        static let tertiary = "file3"
        
        static var all: [String] {
            [primary, secondary, tertiary]
        }
    }
    
    /// Image compression settings
    enum Compression {
        static let quality: CGFloat = 0.9
        static let maxThumbnailSize: CGFloat = 200
    }
    
    /// Polling interval for job status (in nanoseconds)
    static let pollIntervalNanoseconds: UInt64 = 3_000_000_000  // 3 seconds
    
    /// Minimum values for generation settings
    enum MinValues {
        static let steps: Double = 10
        static let cfgScale: Double = 1.0
    }
    
    /// Maximum values for generation settings
    enum MaxValues {
        static let steps: Double = 75
        static let cfgScale: Double = 8.0
    }
}

// Build an absolute URL from Settings API URL + relative result_url
func absoluteResultURL(_ relative: String) -> URL? {
    Settings.shared.apiURL?.appendingPathComponent(relative)
}

// Save a UIImage to Photos (requires NSPhotoLibraryAddUsageDescription)
func saveImageToPhotos(_ image: UIImage, onDone: @escaping (Error?) -> Void) {
    PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        }, completionHandler: { ok, err in
            DispatchQueue.main.async { onDone(ok ? nil : err) }
        })
    }
}

// MARK: - Config
// Now using Settings.shared.apiURL instead of hardcoded BASE_URL

// MARK: - DTOs
struct SubmitResponse: Codable {
    let jobId: String
    let status: String
    enum CodingKeys: String, CodingKey { case jobId = "job_id", status }
}

struct JobStatus: Codable {
    let id: String
    let status: String            // "queued" | "running" | "succeeded" | "failed"
    let progress: Double
    let prompt: String
    let resultURL: String?
    let error: String?
    enum CodingKeys: String, CodingKey {
        case id, status, progress, prompt, error
        case resultURL = "result_url"
    }
}

struct ServerStatus: Codable {
    let ok: Bool
    let model: String
    let modelLoaded: Bool
    let timeoutMinutes: Double
    let minutesSinceLastRequest: Double
    let minutesUntilUnload: Double?
    
    enum CodingKeys: String, CodingKey {
        case ok, model
        case modelLoaded = "model_loaded"
        case timeoutMinutes = "timeout_minutes"
        case minutesSinceLastRequest = "minutes_since_last_request"
        case minutesUntilUnload = "minutes_until_unload"
    }
}

// MARK: - API
final class APIClient: NSObject, ObservableObject, URLSessionTaskDelegate {
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = true
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    // MARK: - Error Parsing

    /// Parse error response from server and extract meaningful message
    private func parseServerError(data: Data, statusCode: Int) -> String {
        // Try to parse as structured error response
        struct ServerError: Decodable {
            let error: String?
            let detail: String?
            let details: [Detail]?

            struct Detail: Decodable {
                let field: String?
                let message: String?
            }
        }

        if let serverError = try? JSONDecoder().decode(ServerError.self, from: data) {
            // Prefer structured details if available
            if let details = serverError.details, !details.isEmpty {
                return details.compactMap { $0.message }.joined(separator: "; ")
            }
            // Fall back to single error or detail
            return serverError.error ?? serverError.detail ?? "Request failed with status \(statusCode)"
        }

        // Fall back to raw string if JSON parsing fails
        if let rawString = String(data: data, encoding: .utf8), !rawString.isEmpty {
            return rawString
        }

        return "Request failed with status \(statusCode)"
    }

    /// Check response and throw appropriate error with server message
    private func checkResponse(_ data: Data, _ resp: URLResponse) throws {
        guard let http = resp as? HTTPURLResponse else {
            throw NSError(domain: "api", code: 0, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }

        guard (200..<300).contains(http.statusCode) else {
            let serverMessage = parseServerError(data: data, statusCode: http.statusCode)
            throw NSError(
                domain: "api",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: serverMessage]
            )
        }
    }

    // MARK: - API Methods

    func submitEdit(imageDatas: [Data],
                    prompt: String,
                    steps: Int,
                    trueCfgScale: Double,
                    seed: Int? = nil) async throws -> SubmitResponse {

        guard let baseURL = Settings.shared.apiURL else {
            throw NSError(domain: "api", code: 0, userInfo: [NSLocalizedDescriptionKey: "Invalid API endpoint"])
        }
        var req = URLRequest(url: baseURL.appendingPathComponent("/edit"))
        let boundary = "----BOUNDARY-\(UUID().uuidString)"
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        func addField(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data())
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data())
            body.append("\(value)\r\n".data())
        }
        // fields expected by your FastAPI server
        addField(Constants.FormFields.prompt, prompt)
        addField(Constants.FormFields.numInferenceSteps, String(steps))
        addField(Constants.FormFields.trueCfgScale, String(trueCfgScale))
        if let seed { addField(Constants.FormFields.seed, String(seed)) }

        // Add images using zip - automatically stops at the shorter collection
        for (index, (imageData, fieldName)) in zip(imageDatas, Constants.ImageFields.all).enumerated() {
            body.append("--\(boundary)\r\n".data())
            body.append("Content-Disposition: form-data; name=\"\(fieldName)\"; filename=\"image\(index + 1).jpg\"\r\n".data())
            body.append("Content-Type: image/jpeg\r\n\r\n".data())
            body.append(imageData)
            body.append("\r\n".data())
        }

        body.append("--\(boundary)--\r\n".data())
        req.httpBody = body

        let (data, resp) = try await session.data(for: req)
        try checkResponse(data, resp)
        return try JSONDecoder().decode(SubmitResponse.self, from: data)
    }

    func fetchJob(_ jobId: String) async throws -> JobStatus {
        guard let baseURL = Settings.shared.apiURL else {
            throw NSError(domain: "api", code: 0, userInfo: [NSLocalizedDescriptionKey: "Invalid API endpoint"])
        }
        let url = baseURL.appendingPathComponent("/jobs/\(jobId)")
        let (data, resp) = try await session.data(from: url)
        try checkResponse(data, resp)
        return try JSONDecoder().decode(JobStatus.self, from: data)
    }

    func downloadResult(relativePath: String) async throws -> UIImage {
        guard let baseURL = Settings.shared.apiURL else {
            throw NSError(domain: "api", code: 0, userInfo: [NSLocalizedDescriptionKey: "Invalid API endpoint"])
        }
        let url = baseURL.appendingPathComponent(relativePath)
        let (data, resp) = try await session.data(from: url)
        try checkResponse(data, resp)
        guard let img = UIImage(data: data) else {
            throw NSError(domain: "download", code: 4, userInfo: [NSLocalizedDescriptionKey: "Bad image"])
        }
        return img
    }

    func checkHealth() async throws -> ServerStatus {
        guard let baseURL = Settings.shared.apiURL else {
            throw NSError(domain: "api", code: 0, userInfo: [NSLocalizedDescriptionKey: "Invalid API endpoint"])
        }
        let url = baseURL.appendingPathComponent("/health")
        let (data, resp) = try await session.data(from: url)
        try checkResponse(data, resp)
        return try JSONDecoder().decode(ServerStatus.self, from: data)
    }

    func unloadModel() async throws -> [String: String] {
        guard let baseURL = Settings.shared.apiURL else {
            throw NSError(domain: "api", code: 0, userInfo: [NSLocalizedDescriptionKey: "Invalid API endpoint"])
        }
        let url = baseURL.appendingPathComponent("/model/unload")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"

        let (data, resp) = try await session.data(for: req)
        try checkResponse(data, resp)
        return try JSONDecoder().decode([String: String].self, from: data)
    }

    func deleteResult(imageURL: String, apiEndpoint: String) async throws {
        guard let baseURL = URL(string: apiEndpoint) else {
            throw NSError(domain: "api", code: 0, userInfo: [NSLocalizedDescriptionKey: "Invalid API endpoint"])
        }
        let url = baseURL.appendingPathComponent(imageURL)
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"

        let (data, resp) = try await session.data(for: req)
        try checkResponse(data, resp)
    }

    func cancelJob(_ jobId: String) async throws -> [String: String] {
        guard let baseURL = Settings.shared.apiURL else {
            throw NSError(domain: "api", code: 0, userInfo: [NSLocalizedDescriptionKey: "Invalid API endpoint"])
        }
        let url = baseURL.appendingPathComponent("/jobs/\(jobId)/cancel")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"

        let (data, resp) = try await session.data(for: req)
        try checkResponse(data, resp)
        return try JSONDecoder().decode([String: String].self, from: data)
    }
}

fileprivate extension String {
    func data() -> Data { data(using: .utf8)! }
}

// MARK: - UI
struct ContentView: View {
    @StateObject private var api = APIClient()
    @StateObject private var settings = Settings.shared
    @StateObject private var historyManager = HistoryManager.shared

    // Support for multiple images (1-3)
    @State private var selectedItems: [PhotosPickerItem?] = [nil, nil, nil]
    @State private var pickedImageDatas: [Data?] = [nil, nil, nil]
    @State private var activeImageCount: Int = 1  // Start with 1 image slot
    
    // MARK: - Image Helpers
    
    /// Get UIImage from the stored Data at the given index
    private func imageData(at index: Int) -> Data? {
        guard index >= 0 && index < pickedImageDatas.count else { return nil }
        return pickedImageDatas[index]
    }
    
    /// Get UIImage from the stored Data at the given index
    private func pickedImage(at index: Int) -> UIImage? {
        guard let data = imageData(at: index) else { return nil }
        return UIImage(data: data)
    }

    @State private var prompt: String = ""
    @State private var steps: Double = 0
    @State private var cfg: Double = 0
    @State private var jobId: String?
    @State private var currentJobId: String?
    @State private var statusText: String = "Ready"
    @State private var progress: Double = 0
    @State private var resultImage: UIImage?
    @State private var isBusy: Bool = false
    @State private var errorMessage: String?
    @Environment(\.openURL) private var openURL
    @State private var resultAbsoluteURL: URL?
    @State private var resultRelativeURL: String?
    @State private var showingInputFullScreen = false
    @State private var showingResultFullScreen = false
    @State private var showingSettings = false
    @State private var showingHistory = false
    @State private var serverStatus: ServerStatus?
    @State private var healthCheckTimer: Timer?

    var body: some View {
        NavigationView {
            ZStack {
                // Background color
                Color(UIColor.systemGroupedBackground)
                    .ignoresSafeArea()
                    .onTapGesture {
                        hideKeyboard()
                    }
                
                ScrollView {
                    VStack(spacing: 20) {
                        // Header Section
                        VStack(spacing: 16) {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("AI Image Editor")
                                        .font(.largeTitle)
                                        .fontWeight(.bold)
                                    HStack(spacing: 8) {
                                        Text("Transform your images with AI")
                                            .font(.subheadline)
                                            .foregroundColor(.secondary)
                                        
                                        // Server status indicator
                                        if let status = serverStatus {
                                            HStack(spacing: 4) {
                                                Circle()
                                                    .fill(status.modelLoaded ? Color.green : Color.orange)
                                                    .frame(width: 8, height: 8)
                                                Text(status.modelLoaded ? "Model Ready" : "Model Unloaded")
                                                    .font(.caption2)
                                                    .foregroundColor(.secondary)
                                                if status.modelLoaded, let minutes = status.minutesUntilUnload {
                                                    Text("(\(Int(minutes))m)")
                                                        .font(.caption2)
                                                        .foregroundColor(.secondary.opacity(0.7))
                                                }
                                            }
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(Color(UIColor.tertiarySystemGroupedBackground))
                                            .cornerRadius(8)
                                        }
                                    }
                                }
                                Spacer()
                                
                                HStack(spacing: 16) {
                                    // Model unload button (subtle)
                                    if serverStatus?.modelLoaded == true {
                                        Button {
                                            Task { await unloadModel() }
                                        } label: {
                                            Image(systemName: "moon.zzz")
                                                .font(.title3)
                                                .foregroundColor(.secondary.opacity(0.7))
                                        }
                                        .help("Unload model to free memory")
                                    }
                                    
                                    Button {
                                        hideKeyboard()
                                        showingHistory = true
                                    } label: {
                                        Image(systemName: "clock.arrow.circlepath")
                                            .font(.title2)
                                            .foregroundColor(.secondary)
                                    }
                                    
                                    Button {
                                        hideKeyboard()
                                        showingSettings = true
                                    } label: {
                                        Image(systemName: "gearshape.fill")
                                            .font(.title2)
                                            .foregroundColor(.secondary)
                                    }
                                }
                            }
                            .padding(.horizontal)
                            .padding(.top)
                            
                            // Image Picker Card - Multiple Images
                            VStack(spacing: 16) {
                                // Display all active image slots
                                ForEach(0..<activeImageCount, id: \.self) { index in
                                    VStack(spacing: 12) {
                                        HStack {
                                            Text("Image \(index + 1)")
                                                .font(.headline)
                                                .foregroundColor(index == 0 ? .primary : .secondary)

                                            if index == 0 && activeImageCount == 1 {
                                                Text("(Required)")
                                                    .font(.caption)
                                                    .foregroundColor(.secondary)
                                            }

                                            Spacer()

                                            // Remove button - show for all images when there are 2+ images
                                            // Only show for images 2+ when there's just 1 image
                                            if activeImageCount > 1 {
                                                Button {
                                                    removeImage(at: index)
                                                } label: {
                                                    Image(systemName: "trash")
                                                        .font(.caption)
                                                        .foregroundColor(.red)
                                                }
                                            }
                                        }

                                        // Photo picker for this slot
                                        PhotosPicker(selection: Binding(
                                            get: { selectedItems[index] },
                                            set: { newValue in
                                                selectedItems[index] = newValue
                                                Task { await loadPhoto(newValue, at: index) }
                                            }
                                        ), matching: .images, photoLibrary: .shared()) {
                                            HStack {
                                                Image(systemName: pickedImage(at: index) == nil ? "photo.badge.plus" : "photo.on.rectangle.angled")
                                                    .font(.title3)
                                                Text(pickedImage(at: index) == nil ? "Select Image \(index + 1)" : "Change Image \(index + 1)")
                                                    .fontWeight(.medium)
                                            }
                                            .foregroundColor(.white)
                                            .padding()
                                            .frame(maxWidth: .infinity)
                                            .background(
                                                LinearGradient(
                                                    colors: [Color.blue, Color.blue.opacity(0.8)],
                                                    startPoint: .leading,
                                                    endPoint: .trailing
                                                )
                                            )
                                            .cornerRadius(12)
                                        }

                                        // Image preview
                                        if let ui = pickedImage(at: index) {
                                            Image(uiImage: ui)
                                                .resizable()
                                                .scaledToFit()
                                                .frame(maxHeight: 200)
                                                .cornerRadius(12)
                                                .shadow(color: .black.opacity(0.1), radius: 10, x: 0, y: 5)
                                                .onTapGesture {
                                                    showingInputFullScreen = true
                                                }
                                        }
                                    }
                                    .padding()
                                    .background(Color(UIColor.tertiarySystemGroupedBackground))
                                    .cornerRadius(16)
                                }

                                // Add Image button (show when < 3 images)
                                if activeImageCount < 3 {
                                    Button {
                                        withAnimation {
                                            activeImageCount += 1
                                        }
                                    } label: {
                                        HStack {
                                            Image(systemName: "plus.circle.fill")
                                                .font(.title3)
                                            Text("Add Image (\(activeImageCount + 1)/3)")
                                                .fontWeight(.medium)
                                        }
                                        .foregroundColor(.blue)
                                        .padding()
                                        .frame(maxWidth: .infinity)
                                        .background(Color(UIColor.tertiarySystemGroupedBackground))
                                        .cornerRadius(12)
                                    }
                                }

                                if activeImageCount > 1 {
                                    Text("Tip: Reference images in your prompt as 'image 1', 'image 2', etc.")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .padding(.horizontal, 8)
                                }
                            }
                            .padding()
                            .background(Color(UIColor.secondarySystemGroupedBackground))
                            .cornerRadius(20)
                            .padding(.horizontal)
                        }
                        
                        // Prompt Card
                        VStack(alignment: .leading, spacing: 16) {
                            Text("Edit Instructions")
                                .font(.headline)
                            
                            TextField("Describe how you want to transform the image...", text: $prompt, axis: .vertical)
                                .padding()
                                .background(Color(UIColor.tertiarySystemGroupedBackground))
                                .cornerRadius(12)
                                .lineLimit(3...6)
                            
                            // Validation message
                            if let error = promptValidationError {
                                Text(error)
                                    .font(.caption)
                                    .foregroundColor(.red)
                            }
                        }
                        .padding()
                        .background(Color(UIColor.secondarySystemGroupedBackground))
                        .cornerRadius(20)
                        .padding(.horizontal)
                        
                        // Settings Card
                        VStack(spacing: 20) {
                            Text("Generation Settings")
                                .font(.headline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Label("Steps", systemImage: "slider.horizontal.3")
                                        .foregroundColor(.secondary)
                                    Spacer()
                                    Text("\(Int(steps))")
                                        .fontWeight(.medium)
                                        .foregroundColor(.blue)
                                }
                                Slider(value: $steps, in: 10...75, step: 1)
                                    .accentColor(.blue)
                            }
                            
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Label("Guidance Scale", systemImage: "wand.and.rays")
                                        .foregroundColor(.secondary)
                                    Spacer()
                                    Text(String(format: "%.1f", cfg))
                                        .fontWeight(.medium)
                                        .foregroundColor(.purple)
                                }
                                Slider(value: $cfg, in: 1.0...8.0, step: 0.1)
                                    .accentColor(.purple)
                            }
                        }
                        .padding()
                        .background(Color(UIColor.secondarySystemGroupedBackground))
                        .cornerRadius(20)
                        .padding(.horizontal)
                        
                        // Generate Button
                        Button {
                            hideKeyboard()
                            Task { await submit() }
                        } label: {
                            HStack {
                                if isBusy {
                                    ProgressView()
                                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                        .scaleEffect(0.8)
                                } else {
                                    Image(systemName: "sparkles")
                                }
                                Text(isBusy ? "Processing..." : "Generate")
                                    .fontWeight(.semibold)
                            }
                            .foregroundColor(.white)
                            .padding()
                            .frame(maxWidth: .infinity)
                            .background(
                                LinearGradient(
                                    colors: (canSubmit && !isBusy) ? [Color.purple, Color.blue] : [Color.gray, Color.gray.opacity(0.8)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .cornerRadius(16)
                            .shadow(color: (canSubmit && !isBusy) ? Color.blue.opacity(0.3) : Color.clear, radius: 10, x: 0, y: 5)
                        }
                        .disabled(!canSubmit || isBusy)
                        .padding(.horizontal)
                        
                        // Status Card
                        if isBusy || statusText != "Ready" {
                            VStack(spacing: 12) {
                                HStack {
                                    Image(systemName: statusIcon)
                                        .foregroundColor(statusColor)
                                    Text(statusText)
                                        .font(.headline)
                                    Spacer()
                                    if isBusy {
                                        Text("\(Int(progress))%")
                                            .font(.caption)
                                            .fontWeight(.medium)
                                            .foregroundColor(.secondary)
                                    }
                                }

                                ProgressView(value: progress/100.0)
                                    .progressViewStyle(LinearProgressViewStyle(tint: statusColor))
                                    .scaleEffect(x: 1, y: 2, anchor: .center)

                                // Cancel button when generating
                                if isBusy, let currentJobId = currentJobId {
                                    Button {
                                        Task {
                                            await cancelJob(currentJobId)
                                        }
                                    } label: {
                                        HStack {
                                            Image(systemName: "xmark.circle")
                                            Text("Cancel")
                                        }
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 20)
                                        .padding(.vertical, 10)
                                        .background(Color.red)
                                        .cornerRadius(12)
                                    }
                                }
                            }
                            .padding()
                            .background(Color(UIColor.secondarySystemGroupedBackground))
                            .cornerRadius(20)
                            .padding(.horizontal)
                        }
                        
                        // Result Card
                        if let ri = resultImage {
                            VStack(spacing: 16) {
                                HStack {
                                    Text("Generated Image")
                                        .font(.headline)
                                    Spacer()
                                    Button {
                                        showingResultFullScreen = true
                                    } label: {
                                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                }
                                
                                Image(uiImage: ri)
                                    .resizable()
                                    .scaledToFit()
                                    .cornerRadius(16)
                                    .shadow(color: .black.opacity(0.1), radius: 10, x: 0, y: 5)
                                    .onTapGesture {
                                        showingResultFullScreen = true
                                    }
                                
                                // Action Buttons
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 12) {
                                        // Save to Photos
                                        Button {
                                            saveImageToPhotos(ri) { err in
                                                withAnimation {
                                                    statusText = err == nil ? "Saved!" : "Save failed"
                                                }
                                                if err == nil {
                                                    Task {
                                                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                                                        withAnimation {
                                                            statusText = "Ready"
                                                        }
                                                    }
                                                }
                                            }
                                        } label: {
                                            Label("Save", systemImage: "square.and.arrow.down")
                                                .font(.caption)
                                                .fontWeight(.medium)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.regular)
                                        
                                        // Share Image
                                        ShareLink(item: Image(uiImage: ri), preview: SharePreview("Generated Image", image: Image(uiImage: ri))) {
                                            Label("Share", systemImage: "square.and.arrow.up")
                                                .font(.caption)
                                                .fontWeight(.medium)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.regular)
                                        
                                        // Open in Safari
                                        if let url = resultAbsoluteURL {
                                            Button {
                                                openURL(url)
                                            } label: {
                                                Label("Web", systemImage: "safari")
                                                    .font(.caption)
                                                    .fontWeight(.medium)
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.regular)
                                        }
                                    }
                                }
                            }
                            .padding()
                            .background(Color(UIColor.secondarySystemGroupedBackground))
                            .cornerRadius(20)
                            .padding(.horizontal)
                        }
                        
                        // Error Message
                        if let err = errorMessage {
                            HStack {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(.red)
                                Text(err)
                                    .font(.footnote)
                            }
                            .padding()
                            .background(Color.red.opacity(0.1))
                            .cornerRadius(12)
                            .padding(.horizontal)
                        }
                        
                        Spacer(minLength: 30)
                    }
                }
            }
            .navigationBarHidden(true)
        }
        .fullScreenCover(isPresented: $showingInputFullScreen) {
            if let image = pickedImage(at: 0) {
                FullScreenImageView(image: image, title: "Input Image", isPresented: $showingInputFullScreen)
            }
        }
        .fullScreenCover(isPresented: $showingResultFullScreen) {
            if let image = resultImage {
                FullScreenImageView(image: image, title: "Generated Image", isPresented: $showingResultFullScreen)
            }
        }
        .sheet(isPresented: $showingSettings) {
            SettingsView()
        }
        .sheet(isPresented: $showingHistory) {
            HistoryView(apiClient: api)
        }
        .onAppear {
            // Initialize with settings values if not already set
            if steps == 0 {
                steps = settings.defaultSteps
            }
            if cfg == 0 {
                cfg = settings.defaultCFGScale
            }
            
            // Start health check polling
            startHealthCheckPolling()
        }
        .onDisappear {
            // Stop health check polling
            healthCheckTimer?.invalidate()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            // Immediate health check when returning to app
            Task {
                await performHealthCheck()
            }
        }
    }
    
    // Helper function to dismiss keyboard
    private func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
    
    // Computed properties for status styling
    private var statusIcon: String {
        switch statusText.lowercased() {
        case "ready": return "checkmark.circle.fill"
        case "uploading…", "queued", "running": return "arrow.clockwise.circle.fill"
        case "succeeded": return "checkmark.circle.fill"
        case "failed": return "xmark.circle.fill"
        case "saved!": return "checkmark.circle.fill"
        default: return "info.circle.fill"
        }
    }
    
    private var statusColor: Color {
        switch statusText.lowercased() {
        case "ready", "succeeded", "saved!": return .green
        case "uploading…", "queued", "running": return .blue
        case "failed", "save failed": return .red
        default: return .secondary
        }
    }

    // MARK: - Validation
    
    /// Minimum prompt length required for submission
    private static let minPromptLength = 3
    
    /// Validates that the prompt meets minimum requirements
    private var isPromptValid: Bool {
        prompt.trimmingCharacters(in: .whitespacesAndNewlines).count >= Self.minPromptLength
    }
    
    /// Validation error message, or nil if valid
    private var promptValidationError: String? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "Please enter a prompt"
        } else if trimmed.count < Self.minPromptLength {
            return "Prompt is too short (minimum \(Self.minPromptLength) characters)"
        }
        return nil
    }
    
    /// Computed property to check if first image is present
    private var hasFirstImage: Bool {
        pickedImageDatas[0] != nil
    }
    
    /// Whether the form is ready to submit
    private var canSubmit: Bool {
        hasFirstImage && isPromptValid
    }

    // MARK: - Actions
    private func removeImage(at index: Int) {
        // Can't remove if only one image (need at least one)
        guard activeImageCount > 1 && index >= 0 && index < activeImageCount else { return }

        withAnimation {
            // Shift images down to fill the gap
            for i in index..<(activeImageCount - 1) {
                pickedImageDatas[i] = pickedImageDatas[i + 1]
                selectedItems[i] = selectedItems[i + 1]
            }

            // Clear the last slot
            let lastIndex = activeImageCount - 1
            pickedImageDatas[lastIndex] = nil
            selectedItems[lastIndex] = nil

            // Decrease active count
            activeImageCount -= 1
        }
    }

    private func loadPhoto(_ item: PhotosPickerItem?, at index: Int) async {
        guard let item, index >= 0, index < Constants.ImageFields.all.count else { return }
        do {
            // Prefer JPEG for size; Photos may deliver HEIC/PNG—convert below
            if let data = try await item.loadTransferable(type: Data.self),
               let ui = UIImage(data: data) {
                // Re-encode as medium JPEG to keep uploads snappy
                let jpeg = ui.jpegData(compressionQuality: Constants.Compression.quality) ?? data
                withAnimation {
                    self.pickedImageDatas[index] = jpeg
                }
            }
        } catch {
            withAnimation {
                self.errorMessage = "Failed to load photo: \(error.localizedDescription)"
            }
        }
    }

    @MainActor
    private func submit() async {
        // Validate inputs
        if let validationError = promptValidationError {
            errorMessage = validationError
            return
        }

        // Collect all non-nil image datas
        let imageDatas = pickedImageDatas.compactMap { $0 }
        guard !imageDatas.isEmpty else {
            errorMessage = "Please select at least one image"
            return
        }

        withAnimation {
            isBusy = true
            resultImage = nil
            statusText = "Uploading…"
            progress = 0
            errorMessage = nil
        }
        jobId = nil
        currentJobId = nil

        do {
            let resp = try await api.submitEdit(
                imageDatas: imageDatas,
                prompt: prompt,
                steps: Int(steps),
                trueCfgScale: cfg
            )
            jobId = resp.jobId
            currentJobId = resp.jobId
            withAnimation {
                statusText = "Queued"
            }
            // Poll every <= 3s until terminal state
            try await poll(jobId: resp.jobId)
        } catch {
            withAnimation {
                errorMessage = "Submit failed: \(error.localizedDescription)"
                statusText = "Ready"
                isBusy = false
                currentJobId = nil
            }
        }
    }

    @MainActor
    private func poll(jobId: String) async throws {
        while true {
            let job = try await api.fetchJob(jobId)
            withAnimation {
                progress = min(100, max(0, job.progress))
                statusText = job.status.capitalized
            }

            if job.status == "succeeded" {
                if let path = job.resultURL {
                    let img = try await api.downloadResult(relativePath: path)
                    withAnimation {
                        resultImage = img
                        statusText = "Ready"
                    }
                    resultAbsoluteURL = absoluteResultURL(path)   // <- keep the URL for share/open
                    resultRelativeURL = path

                    // Save to history
                    historyManager.addItem(
                        prompt: prompt,
                        imageURL: path,
                        image: img,
                        steps: Int(steps),
                        cfgScale: cfg,
                        apiEndpoint: settings.apiEndpoint
                    )
                }
                withAnimation {
                    isBusy = false
                    currentJobId = nil
                }
                return
            } else if job.status == "failed" || job.status == "cancelled" {
                withAnimation {
                    errorMessage = job.status == "cancelled" ? "Job cancelled" : (job.error ?? "Job failed")
                    statusText = "Ready"
                    isBusy = false
                    currentJobId = nil
                }
                return
            }

            try await Task.sleep(nanoseconds: Constants.pollIntervalNanoseconds)
        }
    }

    @MainActor
    private func cancelJob(_ jobId: String) async {
        do {
            _ = try await api.cancelJob(jobId)
            // The poll loop will pick up the cancelled status and update UI
        } catch {
            withAnimation {
                errorMessage = "Cancel failed: \(error.localizedDescription)"
            }
        }
    }

    private func startHealthCheckPolling() {
        // Initial health check
        Task {
            await performHealthCheck()
        }
        
        // Poll every 30 seconds
        healthCheckTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            Task {
                await self.performHealthCheck()
            }
        }
    }
    
    @MainActor
    private func performHealthCheck() async {
        do {
            let status = try await api.checkHealth()
            withAnimation {
                self.serverStatus = status
            }
            // On successful health check, retry any pending deletions for this endpoint
            historyManager.retryPendingDeletions(for: settings.apiEndpoint, using: api)
        } catch {
            // Silently fail - don't show errors for background health checks
            print("Health check failed: \(error)")
        }
    }
    
    @MainActor
    private func unloadModel() async {
        do {
            _ = try await api.unloadModel()
            // Refresh status after unload
            await performHealthCheck()
            withAnimation {
                statusText = "Model unloaded"
            }
            Task {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                withAnimation {
                    statusText = "Ready"
                }
            }
        } catch {
            withAnimation {
                errorMessage = "Failed to unload model"
            }
        }
    }
}
