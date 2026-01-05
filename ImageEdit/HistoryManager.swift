//
//  HistoryManager.swift
//  ImageEdit
//
//  Created by Assistant on 8/21/25.
//

import Foundation
import UIKit
import Combine

struct PendingDeletion: Codable {
    let imageURL: String
    let apiEndpoint: String
    let createdAt: Date
    var lastAttemptedAt: Date?
}

class HistoryManager: ObservableObject {
    static let shared = HistoryManager()

    @Published var items: [HistoryItem] = []
    private var pendingDeletions: [PendingDeletion] = []

    private let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    private let historyFile = "image_history.json"
    private let pendingDeletionsFile = "pending_deletions.json"

    private init() {
        loadHistory()
        loadPendingDeletions()
    }
    
    // Save a new history item
    func addItem(prompt: String, imageURL: String, image: UIImage, steps: Int, cfgScale: Double, apiEndpoint: String) {
        // Create thumbnail (max 200x200)
        let thumbnailData = createThumbnail(from: image)
        
        let item = HistoryItem(
            prompt: prompt,
            imageURL: imageURL,
            thumbnailData: thumbnailData,
            steps: steps,
            cfgScale: cfgScale,
            apiEndpoint: apiEndpoint
        )
        
        items.insert(item, at: 0) // Add to beginning
        
        // Keep only last 100 items
        if items.count > 100 {
            items = Array(items.prefix(100))
        }
        
        saveHistory()
    }
    
    // Delete an item
    func deleteItem(_ item: HistoryItem) {
        items.removeAll { $0.id == item.id }
        saveHistory()
    }
    
    // Clear all history
    func clearHistory() {
        items.removeAll()
        saveHistory()
    }
    
    // Create thumbnail from image
    private func createThumbnail(from image: UIImage) -> Data? {
        let maxSize: CGFloat = 200
        let scale = min(maxSize / image.size.width, maxSize / image.size.height)
        let newSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        
        UIGraphicsBeginImageContextWithOptions(newSize, false, 0.0)
        defer { UIGraphicsEndImageContext() }
        
        image.draw(in: CGRect(origin: .zero, size: newSize))
        guard let thumbnailImage = UIGraphicsGetImageFromCurrentImageContext() else { return nil }
        
        return thumbnailImage.jpegData(compressionQuality: 0.7)
    }
    
    // Save history to disk
    private func saveHistory() {
        let url = documentsPath.appendingPathComponent(historyFile)
        
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(items)
            try data.write(to: url)
        } catch {
            print("Failed to save history: \(error)")
        }
    }
    
    // Load history from disk
    private func loadHistory() {
        let url = documentsPath.appendingPathComponent(historyFile)

        guard FileManager.default.fileExists(atPath: url.path) else { return }

        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            items = try decoder.decode([HistoryItem].self, from: data)
        } catch {
            print("Failed to load history: \(error)")
        }
    }

    // MARK: - Pending Deletions

    private func savePendingDeletions() {
        let url = documentsPath.appendingPathComponent(pendingDeletionsFile)

        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(pendingDeletions)
            try data.write(to: url)
        } catch {
            print("Failed to save pending deletions: \(error)")
        }
    }

    private func loadPendingDeletions() {
        let url = documentsPath.appendingPathComponent(pendingDeletionsFile)

        guard FileManager.default.fileExists(atPath: url.path) else { return }

        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            pendingDeletions = try decoder.decode([PendingDeletion].self, from: data)
        } catch {
            print("Failed to load pending deletions: \(error)")
        }
    }

    // Delete item with server sync attempt
    func deleteItemWithServerSync(_ item: HistoryItem, using apiClient: APIClient) {
        // Remove from local storage immediately
        items.removeAll { $0.id == item.id }
        saveHistory()

        // Attempt server deletion in background
        Task {
            do {
                try await apiClient.deleteResult(imageURL: item.imageURL, apiEndpoint: item.apiEndpoint)
                // Success - no need to track
            } catch {
                // Failed - add to pending deletions for later retry
                let pending = PendingDeletion(
                    imageURL: item.imageURL,
                    apiEndpoint: item.apiEndpoint,
                    createdAt: Date(),
                    lastAttemptedAt: Date()
                )
                pendingDeletions.append(pending)
                savePendingDeletions()
            }
        }
    }

    // Retry pending deletions for a specific endpoint
    func retryPendingDeletions(for apiEndpoint: String, using apiClient: APIClient) {
        let oneHourAgo = Date().addingTimeInterval(-3600)

        Task {
            var indicesToRemove: [Int] = []

            for (index, pending) in pendingDeletions.enumerated() {
                // Only retry for matching endpoint
                guard pending.apiEndpoint == apiEndpoint else { continue }

                // Don't retry if attempted less than 1 hour ago
                if let lastAttempt = pending.lastAttemptedAt, lastAttempt > oneHourAgo {
                    continue
                }

                do {
                    try await apiClient.deleteResult(imageURL: pending.imageURL, apiEndpoint: pending.apiEndpoint)
                    // Success - mark for removal
                    indicesToRemove.append(index)
                } catch {
                    // Failed - update lastAttemptedAt (keep in list)
                    pendingDeletions[index].lastAttemptedAt = Date()
                }
            }

            // Remove successful deletions (in reverse order to preserve indices)
            for index in indicesToRemove.reversed() {
                pendingDeletions.remove(at: index)
            }

            savePendingDeletions()
        }
    }
}