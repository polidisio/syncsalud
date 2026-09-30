import SwiftUI

struct OnboardingView: View {
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @State private var currentPage = 0
    @Environment(HealthKitService.self) private var healthService

    var body: some View {
        ZStack {
            backgroundColor
                .ignoresSafeArea()

            TabView(selection: $currentPage) {
                welcomePage
                    .tag(0)

                healthKitPage
                    .tag(1)

                iCloudPage
                    .tag(2)

                analyticsPage
                    .tag(3)

                completionPage
                    .tag(4)
            }
            #if os(iOS)
            .tabViewStyle(.page(indexDisplayMode: .never))
            #endif
            .animation(.easeInOut, value: currentPage)
        }
    }

    // MARK: - Pages

    private var welcomePage: some View {
        VStack(spacing: 32) {
            Spacer()

            Image(systemName: "heart.text.square.fill")
                .font(.system(size: 80))
                .foregroundStyle(.blue)

            VStack(spacing: 12) {
                Text("onboarding.welcome.title".localized())
                    .font(.largeTitle.bold())

                Text("onboarding.welcome.subtitle".localized())
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Spacer()

            pageIndicator(total: 5, current: 0)

            Button {
                withAnimation { currentPage = 1 }
            } label: {
                Text("onboarding.welcome.button".localized())
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.blue)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 48)
        }
    }

    private var healthKitPage: some View {
        VStack(spacing: 32) {
            Spacer()

            Image(systemName: "heart.circle.fill")
                .font(.system(size: 80))
                .foregroundStyle(.red)

            VStack(spacing: 12) {
                Text("onboarding.health.title".localized())
                    .font(.largeTitle.bold())

                Text("onboarding.health.description".localized())
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Text("onboarding.health.reassurance".localized())
                    .font(.subheadline)
                    .foregroundStyle(.green)
            }

            Spacer()

            pageIndicator(total: 5, current: 1)

            Button {
                Task {
                    await healthService.requestAuthorization()
                    withAnimation { currentPage = 2 }
                }
            } label: {
                HStack(spacing: 8) {
                    if healthService.isLoading {
                        ProgressView().tint(.white)
                    }
                    Text("onboarding.health.grant".localized())
                }
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding()
                .background(Color.blue)
                .foregroundStyle(.white)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .disabled(healthService.isLoading)
            .padding(.horizontal, 32)
            .padding(.bottom, 48)
        }
    }

    private var iCloudPage: some View {
        VStack(spacing: 32) {
            Spacer()

            Image(systemName: "icloud.circle.fill")
                .font(.system(size: 80))
                .foregroundStyle(.blue)

            VStack(spacing: 12) {
                Text("onboarding.icloud.title".localized())
                    .font(.largeTitle.bold())

                Text("onboarding.icloud.description".localized())
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Text("onboarding.icloud.hint".localized())
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            pageIndicator(total: 5, current: 2)

            Button {
                withAnimation { currentPage = 3 }
            } label: {
                Text("onboarding.icloud.understood".localized())
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.blue)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 48)
        }
    }

    /// Consentimiento explícito (opt-in): dos botones, nada preseleccionado.
    private var analyticsPage: some View {
        VStack(spacing: 32) {
            Spacer()

            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 80))
                .foregroundStyle(.purple)

            VStack(spacing: 12) {
                Text("onboarding.analytics.title".localized())
                    .font(.largeTitle.bold())

                Text("onboarding.analytics.description".localized())
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Text("onboarding.analytics.reassurance".localized())
                    .font(.subheadline)
                    .foregroundStyle(.green)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 24)

            Spacer()

            pageIndicator(total: 5, current: 3)

            VStack(spacing: 12) {
                Button {
                    Analytics.setEnabled(true)
                    withAnimation { currentPage = 4 }
                } label: {
                    Text("onboarding.analytics.allow".localized())
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color.blue)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }

                Button {
                    Analytics.setEnabled(false)
                    withAnimation { currentPage = 4 }
                } label: {
                    Text("onboarding.analytics.decline".localized())
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)

                Text("onboarding.analytics.hint".localized())
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 32)
        }
    }

    private var completionPage: some View {
        VStack(spacing: 32) {
            Spacer()

            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 80))
                .foregroundStyle(.green)

            VStack(spacing: 12) {
                Text("onboarding.complete.title".localized())
                    .font(.largeTitle.bold())

                Text("onboarding.complete.subtitle".localized())
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Spacer()

            pageIndicator(total: 5, current: 4)

            Button {
                hasCompletedOnboarding = true
                Analytics.track("onboarding_completed")
            } label: {
                Text("onboarding.complete.button".localized())
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.green)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 48)
        }
    }

    // MARK: - Helpers

    private var backgroundColor: Color {
        #if os(iOS)
        Color(.systemBackground)
        #else
        Color(NSColor.windowBackgroundColor)
        #endif
    }

    private func pageIndicator(total: Int, current: Int) -> some View {
        HStack(spacing: 8) {
            ForEach(0..<total, id: \.self) { index in
                Circle()
                    .fill(index == current ? Color.blue : Color.gray.opacity(0.3))
                    .frame(width: 8, height: 8)
            }
        }
    }
}

#Preview {
    OnboardingView()
        .environment(HealthKitService())
}
