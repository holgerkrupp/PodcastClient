//
//  ChapterModelActor.swift
//  Raul
//
//  Created by Holger Krupp on 05.05.25.
//


import SwiftData
import Foundation



@ModelActor
actor ChapterModelActor {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "ChapterModelActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    func fetchChapter(byID chapterID: UUID) async -> Marker? {
        let predicate = #Predicate<Marker> { chapter in
            chapter.uuid == chapterID
        }

        do {
            let results = try modelContext.fetch(FetchDescriptor<Marker>(predicate: predicate))
            return results.first
        } catch {
            // print("❌ Error fetching episode for Chapter ID: \(chapterID), Error: \(error)")
            return nil
        }
    }
    
    func shouldPlayChapter(_ chapterID: UUID) async -> Bool {
        guard let chapter = await fetchChapter(byID: chapterID) else { return false }
        return chapter.shouldPlay
    }
    
    func markChapterAsSkipped(_ chapterID: UUID) async {
        guard let chapter = await fetchChapter(byID: chapterID) else { return }
        
        chapter.didSkip = true
        modelContext.saveIfNeeded()
    }

    func setShouldPlay(_ shouldPlay: Bool, for chapterID: UUID) async {
        guard let chapter = await fetchChapter(byID: chapterID) else { return }

        chapter.shouldPlay = shouldPlay
        modelContext.saveIfNeeded()
    }
    
    func setChapterProgress(_ progress: Double, for chapterID: UUID) async {
        guard let chapter = await fetchChapter(byID: chapterID) else { return }
        
        chapter.progress = progress
       modelContext.saveIfNeeded()
    }
    
    func saveAllChanges() async {
        // print("saving Chapter Progress")
        modelContext.saveIfNeeded()
    }
    
}
