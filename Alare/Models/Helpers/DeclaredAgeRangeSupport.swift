//
//  DeclaredAgeRangeSupport.swift
//  Alare
//
//  Created by Cizzuk on 2026/12/26.
//

import SwiftUI

#if canImport(DeclaredAgeRange) && !os(visionOS)
    import DeclaredAgeRange
#endif

extension View {
    func requestDeclaredAgeRangeIfNeeded() -> some View {
        #if canImport(DeclaredAgeRange) && !os(visionOS)
            if #available(iOS 26.2, *) {
                return AnyView(self.modifier(DeclaredAgeRangeRequestModifier()))
            } else {
                return AnyView(self)
            }
        #else
            return AnyView(self)
        #endif
    }
}

#if canImport(DeclaredAgeRange) && !os(visionOS)
    @available(iOS 26.2, *)
    private struct DeclaredAgeRangeRequestModifier: ViewModifier {
        @Environment(\.requestAgeRange) private var requestAgeRange

        func body(content: Content) -> some View {
            content.task {
                await requestAndStoreAgeRange()
            }
        }

        private func requestAndStoreAgeRange() async {
            if userDefaults.object(forKey: "ageRange.lowerBound") != nil
                || userDefaults.object(forKey: "ageRange.upperBound") != nil
                || userDefaults.object(forKey: "ageRange.declaration") != nil
            {
                return
            }

            do {
                guard try await AgeRangeService.shared.isEligibleForAgeFeatures else { return }

                let response = try await requestAgeRange(ageGates: 13, 16, 18)
                switch response {
                case .sharing(let ageRange):
                    if let lowerBound = ageRange.lowerBound {
                        userDefaults.set(lowerBound, forKey: "ageRange.lowerBound")
                    } else {
                        userDefaults.removeObject(forKey: "ageRange.lowerBound")
                    }
                    if let upperBound = ageRange.upperBound {
                        userDefaults.set(upperBound, forKey: "ageRange.upperBound")
                    } else {
                        userDefaults.removeObject(forKey: "ageRange.upperBound")
                    }
                    if let declaration = ageRange.ageRangeDeclaration {
                        userDefaults.set(String(describing: declaration), forKey: "ageRange.declaration")
                    }
                case .declinedSharing:
                    userDefaults.set("declined", forKey: "ageRange.declaration")
                @unknown default:
                    break
                }
            } catch {}
        }
    }
#endif
