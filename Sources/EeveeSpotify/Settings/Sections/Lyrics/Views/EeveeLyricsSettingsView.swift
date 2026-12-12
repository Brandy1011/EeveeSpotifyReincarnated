import SwiftUI

struct EeveeLyricsSettingsView: View {
    @StateObject var viewModel = EeveeLyricsSettingsViewModel()
    @State private var karaokeOptions: KaraokeOptions = UserDefaults.karaokeOptions

    var body: some View {
        List {
            lyricsSourceSection()

            if viewModel.lyricsSource != .notReplaced {
                hideOnErrorSection()
                romanizedLyricsSection()
                qishuiSignerSection()
                
                if viewModel.lyricsSource.supportsCustomLyricsView {
                    karaokeAppearanceSection()
                    SettingsResetSection(visible: karaokeOptions != KaraokeOptions()) { karaokeOptions = KaraokeOptions() }
                }
            }

            SpacerView()
        }
        .eeveeSettingsStyle()
        .animation(.default, value: viewModel.animationValues)
        .onChange(of: karaokeOptions) { UserDefaults.karaokeOptions = $0 }
    }

    @ViewBuilder private func karaokeAppearanceSection() -> some View {
        Section {
            Toggle(
                "karaoke_enabled".localized,
                isOn: $karaokeOptions.enabled
            )

            if karaokeOptions.enabled {
                Picker("karaoke_alignment".localized, selection: $karaokeOptions.textAlignment) {
                    ForEach(KaraokeTextAlignment.allCases, id: \.self) { alignment in
                        Text(alignment.displayName).tag(alignment)
                    }
                }

                Toggle(
                    "karaoke_reversed_direction".localized,
                    isOn: $karaokeOptions.reversedDirection
                )

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("karaoke_background_blur".localized)
                        Spacer()
                        Text(String(format: "%.0f", karaokeOptions.backgroundBlurRadius))
                            .foregroundColor(.gray)
                    }
                    Slider(value: $karaokeOptions.backgroundBlurRadius, in: 0...120, step: 5)
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("karaoke_blur_intensity".localized)
                        Spacer()
                        Text(String(format: "%.1f", karaokeOptions.blurIntensity))
                            .foregroundColor(.gray)
                    }
                    Slider(value: $karaokeOptions.blurIntensity, in: 0...4, step: 0.1)
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("karaoke_inactive_opacity".localized)
                        Spacer()
                        Text(String(format: "%.0f%%", karaokeOptions.inactiveOpacity * 100))
                            .foregroundColor(.gray)
                    }
                    Slider(value: $karaokeOptions.inactiveOpacity, in: 0.1...1.0, step: 0.05)
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("karaoke_glow_intensity".localized)
                        Spacer()
                        Text(String(format: "%.1f", karaokeOptions.glowIntensity))
                            .foregroundColor(.gray)
                    }
                    Slider(value: $karaokeOptions.glowIntensity, in: 0...2, step: 0.1)
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("karaoke_font_size".localized)
                        Spacer()
                        Text(String(format: "%.0f%%", karaokeOptions.fontScale * 100))
                            .foregroundColor(.gray)
                    }
                    Slider(value: $karaokeOptions.fontScale, in: 0.7...1.4, step: 0.05)
                }

                Toggle(
                    "karaoke_simplify_chinese".localized,
                    isOn: $karaokeOptions.simplifyChinese
                )

                Toggle(
                    "karaoke_show_translation".localized,
                    isOn: $karaokeOptions.showTranslation
                )

                Toggle(
                    "karaoke_native_line".localized,
                    isOn: $karaokeOptions.nativeLineKaraoke
                )

                HStack {
                    Text("karaoke_sync_offset".localized)
                    Spacer()
                    Text(karaokeOptions.syncOffsetSeconds == 0
                        ? "0.0s"
                        : String(format: "%+.1fs", karaokeOptions.syncOffsetSeconds))
                        .foregroundColor(.gray)
                    Stepper("", value: $karaokeOptions.syncOffsetSeconds, in: -5...5, step: 0.1)
                        .labelsHidden()
                }
            }
        } header: {
            Text("karaoke_section".localized)
        } footer: {
            Text("karaoke_section_footer".localized)
        }
    }
    
    @ViewBuilder private func romanizedLyricsSection() -> some View {
        Section {
            Toggle(
                "romanized_lyrics".localized,
                isOn: $viewModel.lyricsOptions.romanization
            )
        } footer: {
            Text("romanized_lyrics_description".localized)
        }
    }
    
    // Qishui search needs a signature; without one it answers empty and
    // is skipped. Chinese copy is hardcoded like ManualLyricsMatchView.
    @ViewBuilder private func qishuiSignerSection() -> some View {
        Section {
            Toggle(
                "汽水签名",
                isOn: $viewModel.lyricsOptions.qishuiSignerEnabled
            )

            if viewModel.lyricsOptions.qishuiSignerEnabled {
                HStack {
                    Text("签名服务地址")
                    Spacer()
                    TextField(
                        "http://103.236.75.83:8899/sign",
                        text: $viewModel.lyricsOptions.qishuiSignerURL
                    )
                    .multilineTextAlignment(.trailing)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .keyboardType(.URL)
                }

                HStack {
                    Text("签名令牌")
                    Spacer()
                    SecureField(
                        "令牌",
                        text: $viewModel.lyricsOptions.qishuiSignerToken
                    )
                    .multilineTextAlignment(.trailing)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                }

                if viewModel.lyricsOptions.qishuiSignerURL != LyricsOptions.defaultQishuiSignerURL
                    || viewModel.lyricsOptions.qishuiSignerToken != LyricsOptions.defaultQishuiSignerToken {
                    Button("恢复默认签名服务") {
                        viewModel.lyricsOptions.qishuiSignerURL = LyricsOptions.defaultQishuiSignerURL
                        viewModel.lyricsOptions.qishuiSignerToken = LyricsOptions.defaultQishuiSignerToken
                    }
                }
            }
        } header: {
            Text("汽水音乐")
        } footer: {
            Text("汽水搜索需要签名。关闭后将跳过汽水，直接使用 QQ 音乐等后续来源；签名失败时也会直接落到下一源，不再尝试无签名搜索。地址可填完整的 http(s) 地址，令牌留空则不发送令牌。")
        }
    }

    @ViewBuilder private func hideOnErrorSection() -> some View {
        Section {
            Toggle(
                "hide_lyrics_on_error".localized,
                isOn: $viewModel.lyricsOptions.hideOnError
            )
        } footer: {
            Text("hide_lyrics_on_error_description".localized)
        }
    }
}
