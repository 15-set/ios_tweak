import SwiftUI
import UIKit

struct ContentView: View {
    @AppStorage("level") private var levelRaw = EnhanceLevel.standard.rawValue
    @AppStorage("format") private var formatRaw = ExportFormat.jpeg.rawValue
    @AppStorage("autoSave") private var autoSave = true
    @AppStorage("darkMode") private var darkMode = false

    @State private var original: UIImage?
    @State private var enhanced: UIImage?
    @State private var viewMode = 0 // 0 原图 / 1 增强后 / 2 对比
    @State private var compareRatio: CGFloat = 0.5
    @State private var pickerPresented = false
    @State private var processing = false
    @State private var progress: Double = 0
    @State private var progressText = ""
    @State private var toast: String?
    @State private var alertText: String?

    private var level: EnhanceLevel {
        EnhanceLevel(rawValue: levelRaw) ?? .standard
    }
    private var format: ExportFormat {
        ExportFormat(rawValue: formatRaw) ?? .jpeg
    }
    private var canEnhance: Bool { original != nil && !processing }
    private var canSave: Bool { enhanced != nil && !processing }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    previewCard
                        .padding(.top, 6)

                    Button {
                        runEnhance()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: processing ? "gearshape.2" : "sparkles")
                                .font(.system(size: 18, weight: .semibold))
                            Text(processing ? "正在增强…" : (enhanced == nil ? "变清晰" : "重新增强"))
                                .font(.system(size: 16.5, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(enhanced == nil ? Color.accentColor : Color(.systemGreen))
                        .foregroundColor(.white)
                        .cornerRadius(14)
                        .shadow(color: (enhanced == nil ? Color.accentColor : Color(.systemGreen)).opacity(0.25),
                                radius: 10, y: 5)
                    }
                    .disabled(!canEnhance)
                    .opacity(canEnhance ? 1 : 0.55)
                    .padding(.top, 14)

                    if processing {
                        VStack(spacing: 7) {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color(.tertiarySystemFill))
                                    Capsule().fill(Color.accentColor)
                                        .frame(width: max(4, geo.size.width * CGFloat(progress)))
                                }
                            }
                            .frame(height: 4)
                            Text(progressText)
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }
                        .padding(.top, 12)
                    }

                    HStack(spacing: 10) {
                        Button {
                            original = SamplePhoto.make()
                            enhanced = nil
                            progress = 0
                            viewMode = 0
                            showToast("已载入示例照片")
                        } label: {
                            Label("示例照片", systemImage: "photo")
                                .font(.system(size: 14, weight: .medium))
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .background(cardBackground)
                                .foregroundColor(.accentColor)
                                .cornerRadius(11)
                        }
                        Button {
                            saveResult(silent: false)
                        } label: {
                            Label("保存到相册", systemImage: "square.and.arrow.down")
                                .font(.system(size: 14, weight: .medium))
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .background(cardBackground)
                                .foregroundColor(canSave ? .accentColor : .secondary)
                                .cornerRadius(11)
                        }
                        .disabled(!canSave)
                    }
                    .padding(.top, 10)

                    sectionLabel("增强设置")
                    groupCard {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("增强强度")
                                .font(.system(size: 15.5))
                            Text(level.subtitle)
                                .font(.system(size: 12.5))
                                .foregroundColor(.secondary)
                            segmented(
                                items: EnhanceLevel.allCases.map { $0.title },
                                selection: Binding(
                                    get: { EnhanceLevel.allCases.firstIndex(of: level) ?? 1 },
                                    set: {
                                        levelRaw = EnhanceLevel.allCases[$0].rawValue
                                        enhanced = nil
                                        viewMode = 0
                                    }
                                )
                            )
                            .padding(.top, 10)
                            .padding(.bottom, 12)
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                    }

                    sectionLabel("输出")
                    groupCard {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("自动保存到相册")
                                    .font(.system(size: 15.5))
                                Text("增强完成后直接存入照片")
                                    .font(.system(size: 12.5))
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Toggle("", isOn: $autoSave)
                                .labelsHidden()
                                .tint(.green)
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 50)

                        Divider().padding(.leading, 16)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("导出格式")
                                .font(.system(size: 15.5))
                            Text("增强结果不含任何水印或标识")
                                .font(.system(size: 12.5))
                                .foregroundColor(.secondary)
                            segmented(
                                items: ExportFormat.allCases.map { $0.title },
                                selection: Binding(
                                    get: { ExportFormat.allCases.firstIndex(of: format) ?? 0 },
                                    set: { formatRaw = ExportFormat.allCases[$0].rawValue }
                                )
                            )
                            .padding(.top, 10)
                            .padding(.bottom, 12)
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                    }

                    sectionLabel("关于澄像")
                    groupCard {
                        HStack(spacing: 12) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 30, height: 30)
                                .background(LinearGradient(
                                    colors: [Color(.systemBlue), Color(.systemIndigo)],
                                    startPoint: .topLeading, endPoint: .bottomTrailing))
                                .cornerRadius(8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("澄像 Clarify")
                                    .font(.system(size: 15.5))
                                Text("版本 1.1.0 · 照片超分保真引擎")
                                    .font(.system(size: 12.5))
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 54)

                        Divider().padding(.leading, 16)

                        infoRow("无水印导出", value: "已启用", valueColor: .green)
                        Divider().padding(.leading, 16)
                        infoRow("完全本机运行", value: "不上传照片")
                        Divider().padding(.leading, 16)
                        infoRow("超分模型", value: "RealESRGAN x4plus")
                    }

                    Text("内置完整照片超分模型 RealESRGAN_x4plus（BSD-3-Clause），增强后把全局色彩与曝光锁回原图，保留真实肤色与纹理。所有处理均在本机完成，输出不含水印，可直接存入系统相册。")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .lineSpacing(3)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 24)
                }
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("澄像")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        darkMode.toggle()
                        applyAppearance()
                    } label: {
                        Image(systemName: darkMode ? "sun.max.fill" : "moon.fill")
                            .font(.system(size: 15))
                            .foregroundColor(.accentColor)
                            .frame(width: 32, height: 32)
                            .background(Color(.tertiarySystemFill))
                            .clipShape(Circle())
                    }
                }
            }
            .sheet(isPresented: $pickerPresented) {
                PhotoPicker { image in
                    original = image
                    enhanced = nil
                    progress = 0
                    viewMode = 0
                    showToast("照片已选取")
                }
            }
            .overlay(toastOverlay, alignment: .bottom)
            .alert(isPresented: Binding(get: { alertText != nil }, set: { if !$0 { alertText = nil } })) {
                Alert(title: Text("提示"), message: Text(alertText ?? ""), dismissButton: .default(Text("好")))
            }
        }
        .navigationViewStyle(.stack)
        .accentColor(.blue)
        .onAppear { applyAppearance(); ImageEnhancer.shared.warmUp() }
        .onChange(of: darkMode) { _ in applyAppearance() }
    }

    // MARK: - 预览卡

    private var previewCard: some View {
        VStack(spacing: 0) {
            ZStack {
                if let original = original {
                    GeometryReader { geo in
                        let w = geo.size.width
                        let h = geo.size.height
                        if viewMode == 2, let enhanced = enhanced {
                            ZStack(alignment: .leading) {
                                fullBleed(enhanced, width: w, height: h)
                                fullBleed(original, width: w, height: h)
                                    .frame(width: w * compareRatio)
                                    .clipped()
                                Rectangle()
                                    .fill(Color.white)
                                    .frame(width: 2)
                                    .shadow(radius: 3)
                                    .position(x: w * compareRatio, y: h / 2)
                                Circle()
                                    .fill(Color.white)
                                    .frame(width: 36, height: 36)
                                    .shadow(color: Color.black.opacity(0.25), radius: 5, y: 2)
                                    .overlay(Image(systemName: "chevron.left.and.chevron.right")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundColor(Color(.label)))
                                    .position(x: w * compareRatio, y: h / 2)
                            }
                            .gesture(DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    compareRatio = min(0.95, max(0.05, value.location.x / w))
                                })
                        } else if viewMode == 1, let enhanced = enhanced {
                            fullBleed(enhanced, width: w, height: h)
                        } else {
                            fullBleed(original, width: w, height: h)
                        }
                    }
                    if viewMode == 1 && enhanced != nil {
                        Text("增强后 · 更清晰")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                            .position(x: 72, y: 26)
                    } else if viewMode == 2 && enhanced != nil {
                        HStack {
                            Text("原图").font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.white).padding(.horizontal, 9).padding(.vertical, 4)
                                .background(.ultraThinMaterial, in: Capsule())
                            Spacer()
                            Text("增强后").font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.white).padding(.horizontal, 9).padding(.vertical, 4)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 12)
                        .frame(maxHeight: .infinity, alignment: .top)
                    }
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 34, weight: .medium))
                            .foregroundColor(.white)
                            .frame(width: 66, height: 66)
                            .background(LinearGradient(
                                colors: [Color(.systemBlue), Color(.systemIndigo)],
                                startPoint: .topLeading, endPoint: .bottomTrailing))
                            .cornerRadius(20)
                            .shadow(color: Color(.systemBlue).opacity(0.3), radius: 12, y: 6)
                        Text("选择一张照片")
                            .font(.system(size: 17, weight: .semibold))
                        Text("所有计算在本机完成\n图片不会上传")
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .lineSpacing(3)
                    }
                }
            }
            .frame(height: 300)
            .background(Color(.tertiarySystemBackground))

            HStack(spacing: 8) {
                segmented(
                    items: ["原图", "增强后", "滑动对比"],
                    selection: $viewMode,
                    disabled: enhanced == nil
                )
                Button {
                    pickerPresented = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(.accentColor)
                        .frame(width: 36, height: 34)
                        .background(Color(.tertiarySystemFill))
                        .cornerRadius(9)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .background(cardBackground)
        .cornerRadius(22)
        .shadow(color: Color.black.opacity(0.06), radius: 8, y: 3)
    }

    private func fullBleed(_ image: UIImage, width: CGFloat, height: CGFloat) -> some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFill()
            .frame(width: width, height: height)
            .clipped()
    }

    // MARK: - 通用组件

    private var cardBackground: Color { Color(.secondarySystemGroupedBackground) }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .regular))
            .foregroundColor(.secondary)
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 7)
    }

    private func groupCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .background(cardBackground)
            .cornerRadius(12)
    }

    private func infoRow(_ title: String, value: String, valueColor: Color = .secondary) -> some View {
        HStack {
            Text(title).font(.system(size: 15.5))
            Spacer()
            Text(value).font(.system(size: 14.5)).foregroundColor(valueColor)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 46)
    }

    private func segmented(items: [String], selection: Binding<Int>, disabled: Bool = false) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<items.count, id: \.self) { idx in
                Button {
                    selection.wrappedValue = idx
                    if viewMode == 2 && enhanced == nil { showToast("请先点「变清晰」生成增强图") }
                } label: {
                    Text(items[idx])
                        .font(.system(size: 13, weight: .medium))
                        .frame(maxWidth: .infinity, minHeight: 30)
                        .background(selection.wrappedValue == idx ? cardBackground : Color.clear)
                        .foregroundColor(selection.wrappedValue == idx ? .primary : .secondary)
                        .cornerRadius(7)
                        .shadow(color: selection.wrappedValue == idx ? Color.black.opacity(0.08) : .clear, radius: 2, y: 1)
                }
                .disabled(disabled)
            }
        }
        .padding(2)
        .background(Color(.tertiarySystemFill))
        .cornerRadius(9)
    }

    private var toastOverlay: some View {
        Group {
            if let toast = toast {
                Text(toast)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color(.label).opacity(0.9))
                    .clipShape(Capsule())
                    .padding(.bottom, 36)
                    .transition(.opacity)
            }
        }
    }

    // MARK: - 行为

    private func applyAppearance() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            for window in scene.windows {
                window.overrideUserInterfaceStyle = darkMode ? .dark : .light
            }
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.2)) { toast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.9) {
            withAnimation(.easeInOut(duration: 0.2)) { if toast == text { toast = nil } }
        }
    }

    private func runEnhance() {
        guard let original = original, !processing else { return }
        processing = true
        progress = 0
        progressText = "准备中…"
        ImageEnhancer.shared.enhance(original, level: level, progress: { p, text in
            progress = p
            progressText = text
        }) { result in
            processing = false
            switch result {
            case .success(let image):
                enhanced = image
                viewMode = 2
                showToast("增强完成 · 无水印")
                if autoSave { saveResult(silent: true) }
            case .failure(let error):
                alertText = error.localizedDescription
            }
        }
    }

    private func saveResult(silent: Bool) {
        guard let enhanced = enhanced, let data = format.data(from: enhanced) else {
            if !silent { alertText = "请先增强照片" }
            return
        }
        // 由 CGImage 数据重建 UIImage，保证写入系统相册的是无水印位图
        guard let image = UIImage(data: data) else { return }
        PhotoSaver.save(image) { result in
            switch result {
            case .success:
                showToast(silent ? "已自动保存到相册" : "已保存到相册")
            case .failure(let error):
                if !silent { alertText = error.localizedDescription }
            }
        }
    }
}

// MARK: - 示例照片（程序化生成，无水印）

enum SamplePhoto {
    static func make() -> UIImage {
        let w = 720, h = 960
        let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )!
        // 天空渐变
        let sky = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [
                UIColor(red: 0.11, green: 0.20, blue: 0.36, alpha: 1).cgColor,
                UIColor(red: 0.91, green: 0.52, blue: 0.42, alpha: 1).cgColor,
                UIColor(red: 0.96, green: 0.80, blue: 0.58, alpha: 1).cgColor
            ] as CFArray,
            locations: [0, 0.55, 1]
        )!
        ctx.drawLinearGradient(sky, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: 640),
                               options: CGGradientDrawingOptions(rawValue: 3))
        // 夕阳
        ctx.setFillColor(UIColor(red: 1, green: 0.94, blue: 0.82, alpha: 0.9).cgColor)
        ctx.fillEllipse(in: CGRect(x: 490, y: 230, width: 140, height: 140))
        // 远山
        ctx.setFillColor(UIColor(red: 0.17, green: 0.23, blue: 0.34, alpha: 1).cgColor)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: 0, y: 640))
        ctx.addLine(to: CGPoint(x: 110, y: 430))
        ctx.addLine(to: CGPoint(x: 200, y: 540))
        ctx.addLine(to: CGPoint(x: 330, y: 350))
        ctx.addLine(to: CGPoint(x: 450, y: 520))
        ctx.addLine(to: CGPoint(x: 580, y: 410))
        ctx.addLine(to: CGPoint(x: 720, y: 590))
        ctx.addLine(to: CGPoint(x: 720, y: 640))
        ctx.closePath()
        ctx.fillPath()
        // 水面与灯光
        ctx.setFillColor(UIColor(red: 0.12, green: 0.17, blue: 0.26, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 640, width: w, height: h - 640))
        for i in 0..<26 {
            let bx = CGFloat((i * 97) % 680)
            let by = CGFloat(660 + ((i * 53) % 280))
            let bw = CGFloat(28 + (i * 17) % 55)
            let bh = CGFloat(22 + (i * 29) % 64)
            ctx.setFillColor(i % 3 == 0
                ? UIColor(red: 1, green: 0.79, blue: 0.45, alpha: 0.72).cgColor
                : UIColor(red: 0.34, green: 0.45, blue: 0.62, alpha: 0.5).cgColor)
            ctx.fill(CGRect(x: bx, y: by, width: bw, height: bh))
        }
        guard let sharp = ctx.makeImage() else { return UIImage() }
        // 模拟老照片：轻微模糊 + 噪点，供增强效果演示
        let ci = CIImage(cgImage: sharp)
        let blur = CIFilter(name: "CIGaussianBlur")!
        blur.setValue(ci, forKey: kCIInputImageKey)
        blur.setValue(1.8, forKey: kCIInputRadiusKey)
        let out = blur.outputImage?.cropped(to: ci.extent) ?? ci
        if let cg = CIContext().createCGImage(out, from: ci.extent) {
            return UIImage(cgImage: cg)
        }
        return UIImage(cgImage: sharp)
    }
}
