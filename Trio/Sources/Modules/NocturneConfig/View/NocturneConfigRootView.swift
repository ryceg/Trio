import SwiftUI
import Swinject

extension NocturneConfig {
    struct RootView: BaseView {
        let resolver: Resolver
        @StateObject var state = StateModel()

        @Environment(\.colorScheme) var colorScheme
        @Environment(AppState.self) var appState

        var body: some View {
            List {
                Section(
                    header: Text("Connect to Nocturne"),
                    footer: Text(
                        "In Nocturne, open Settings, then Connectors & apps, and create an API token with read & write access to all health data."
                    )
                ) {
                    TextField("URL", text: $state.url)
                        .disableAutocorrection(true)
                        .textContentType(.URL)
                        .autocapitalization(.none)
                        .keyboardType(.URL)
                        .disabled(state.isConnected)
                    SecureField("API token", text: $state.token)
                        .disableAutocorrection(true)
                        .autocapitalization(.none)
                        .textContentType(.password)
                        .keyboardType(.asciiCapable)
                        .disabled(state.isConnected)

                    if state.isConnecting {
                        HStack {
                            Text("Connecting...")
                            Spacer()
                            ProgressView()
                        }
                    } else if state.isConnected {
                        Label("Connected", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                    if state.message.isNotEmpty {
                        Text(state.message)
                    }

                    if state.isConnected {
                        Button(role: .destructive) {
                            state.disconnect()
                        } label: {
                            Text("Disconnect and Remove").font(.title3)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .buttonStyle(.bordered)
                        .tint(Color.loopRed)
                    } else {
                        Button {
                            Task { await state.connect() }
                        } label: {
                            Text("Connect to Nocturne").font(.title3)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .buttonStyle(.bordered)
                        .disabled(state.url.isEmpty || state.token.isEmpty || state.isConnecting)
                    }
                }
                .listRowBackground(Color.chart)

                if state.isConnected, state.missingScopes.isNotEmpty {
                    Section(
                        header: Text("Missing Permissions"),
                        footer: Text(
                            "Trio cannot upload these records with this token. Create a token with read & write access to all health data, then connect again."
                        )
                    ) {
                        ForEach(state.missingScopes, id: \.self) { scope in
                            Label(scope.rawValue, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                    }
                    .listRowBackground(Color.chart)
                }

                if state.isConnected, let url = URL(string: state.url) {
                    Section {
                        Button {
                            UIApplication.shared.open(url, options: [:], completionHandler: nil)
                        } label: {
                            Label("Open Nocturne", systemImage: "waveform.path.ecg.rectangle").font(.title3).padding()
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .buttonStyle(.bordered)
                    }
                    .listRowBackground(Color.clear)
                }
            }
            .listSectionSpacing(sectionSpacing)
            .scrollContentBackground(.hidden)
            .background(appState.trioBackgroundColor(for: colorScheme))
            .navigationTitle("Nocturne")
            .navigationBarTitleDisplayMode(.automatic)
            .onAppear(perform: configureView)
        }
    }
}
