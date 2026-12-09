import AppKit
import Carbon
import SwiftUI
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary

struct HowToPane: View {
    @ObservedObject var model: MainWindowModel
    @ObservedObject var practice: PracticeProgress
    var embeddedInOnboarding: Bool = false
    var onReturnHome: () -> Void = {}
    var onOpenSettings: (() -> Void)? = nil
    var onFinish: (() -> Void)? = nil

    private static let totalSteps = 5
    private var lesson: PracticeLesson { practice.lesson }

    @State private var hasStarted: Bool
    @State private var heroEntered = false
    @State private var heroPhase = 0
    @State private var fieldFocused = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var zhuyinOn = PracticeCoach.zhuyinIsOn()
    @State private var capsLockOn = CapsLockState.isOn
    @State private var shiftHeld = false
    @State private var currentStage = 0
    @State private var displayedStage = 0
    @State private var lastStableStage = 0
    @State private var previousStage = 0
    @State private var lessonJudged = false
    @State private var stageBadgeCompleted = false
    @State private var badgeRipple = false
    @State private var celebratingTitle: String? = nil
    @State private var celebratingDetail: String? = nil
    @State private var transitionDirection: Int = 1
    @State private var transitionGeneration = 0
    @State private var successPulse = false
    @State private var completedAllStages = false
    @State private var completionEntered = false
    @State private var localMarked = ""
    @State private var localCursor = 0
    @State private var localFramed = ""
    @State private var cursorWhenPanelOpened: Int?
    @State private var eventWarningTitle: String? = nil
    @State private var eventWarningDetail: String? = nil
    @State private var preserveEventWarningOnce = false
    @State private var clearTrigger = 0
    @State private var focusTrigger = 0

    init(
        model: MainWindowModel,
        practice: PracticeProgress,
        embeddedInOnboarding: Bool = false,
        onReturnHome: @escaping () -> Void = {},
        onOpenSettings: (() -> Void)? = nil,
        onFinish: (() -> Void)? = nil
    ) {
        self.model = model
        self.practice = practice
        self.embeddedInOnboarding = embeddedInOnboarding
        self.onReturnHome = onReturnHome
        self.onOpenSettings = onOpenSettings
        self.onFinish = onFinish
        _hasStarted = State(initialValue: embeddedInOnboarding)
        _completedAllStages = State(initialValue: embeddedInOnboarding && practice.showsSummary)
    }

    private var done: (word: String, reading: String)? { practice.doneIsStale ? nil : model.practiceDone }

    private var composingNow: String {
        guard fieldFocused else { return "" }
        return localMarked
    }

    /// The collector's reading of the practice field's composition, when the status it last wrote is about this same text.
    private func captureZhuyin(of marked: String) -> String {
        guard let capture = model.capture, capture.composing == marked else { return "" }
        return capture.zhuyin
    }

    private var zhuyinNow: String {
        guard fieldFocused, !localMarked.isEmpty else { return "" }
        return model.capture?.zhuyin ?? ""
    }

    private var framedNow: String {
        guard fieldFocused, !localMarked.isEmpty else { return "" }
        return localFramed
    }

    private var effectiveCandidatePanelOpen: Bool {
        guard fieldFocused, !localMarked.isEmpty else { return false }
        return model.capture?.candidatePanelOpen ?? false
    }

    private var currentSnapshot: PracticeSnapshot {
        PracticeSnapshot(
            lesson: lesson,
            phase2Running: model.phase2Running,
            missingPermissions: model.missingPermissions,
            fromApp: model.fromApp,
            zhuyinOn: zhuyinOn,
            capsLockOn: capsLockOn,
            shiftHeld: shiftHeld,
            fieldFocused: fieldFocused,
            marked: composingNow,
            zhuyin: zhuyinNow,
            framed: framedNow,
            cursor: localMarked.isEmpty ? 0 : localCursor,
            cursorWhenPanelOpened: effectiveCandidatePanelOpen ? cursorWhenPanelOpened : nil,
            summaryWaitsForField: practice.summaryWaitsForField,
            practicedWord: done?.word ?? practice.practiced?.word,
            candidatePanelOpen: effectiveCandidatePanelOpen,
            lastStableStage: lastStableStage
        )
    }

    private var stateDiagnosis: PracticeStateDiagnosis {
        PracticeCoach.evaluateState(currentSnapshot)
    }

    private struct ActiveInstruction {
        var tone: PracticeTone
        var title: String
        var detail: String
    }

    private var activeInstruction: ActiveInstruction {
        if let celebTitle = celebratingTitle, let celebDetail = celebratingDetail {
            return ActiveInstruction(tone: .guide, title: celebTitle, detail: celebDetail)
        }
        let diag = stateDiagnosis
        if diag.tone == .warning {
            return ActiveInstruction(tone: .warning, title: diag.title, detail: diag.detail)
        }
        if let warnTitle = eventWarningTitle {
            return ActiveInstruction(tone: .warning, title: warnTitle, detail: eventWarningDetail ?? diag.detail)
        }
        return ActiveInstruction(tone: .guide, title: diag.title, detail: diag.detail)
    }

    private static let applePushSpring: Animation = .spring(response: 0.44, dampingFraction: 0.94)
    private static let appleBadgeSpring: Animation = .spring(response: 0.32, dampingFraction: 0.68)

    private var stageSlideTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        let dir: CGFloat = transitionDirection >= 0 ? 1 : -1
        return .asymmetric(
            insertion: .modifier(
                active: AppleSlideModifier(offsetX: 56 * dir, scale: 0.992, opacity: 0),
                identity: AppleSlideModifier(offsetX: 0, scale: 1, opacity: 1)
            ),
            removal: .modifier(
                active: AppleSlideModifier(offsetX: -44 * dir, scale: 0.985, opacity: 0),
                identity: AppleSlideModifier(offsetX: 0, scale: 1, opacity: 1)
            )
        )
    }

    var body: some View {
        ZStack {
            if !hasStarted {
                welcomeLandingView
                    .transition(stageSlideTransition)
            } else if completedAllStages {
                completionView
                    .transition(stageSlideTransition)
            } else {
                activePracticeView
                    .transition(stageSlideTransition)
            }
        }
        .clipped()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            TutorialSound.warmUp()
            refreshInputState()
            let initialStage = stateDiagnosis.stage
            currentStage = initialStage
            displayedStage = initialStage
            previousStage = initialStage
            if !effectiveCandidatePanelOpen {
                lastStableStage = initialStage
            }
            if model.practiceDone != nil && practice.practiced == nil {
                practice.doneIsStale = true
            }
            if embeddedInOnboarding && practice.showsSummary {
                completedAllStages = true
            }
            if hasStarted && !completedAllStages { takeAppleAnswer() }
        }
        .onChange(of: stateDiagnosis.stage) { newStage in
            guard hasStarted, !completedAllStages else { return }
            let oldStage = previousStage
            currentStage = newStage
            previousStage = newStage
            if !effectiveCandidatePanelOpen {
                lastStableStage = newStage
            }
            if newStage > oldStage {
                clearEventWarning()
                preserveEventWarningOnce = false
                advanceWithCelebration(from: oldStage, to: newStage)
            } else if newStage < oldStage {
                transitionGeneration &+= 1
                stageBadgeCompleted = false
                badgeRipple = false
                celebratingTitle = nil
                celebratingDetail = nil
                successPulse = false
                transitionDirection = -1
                withAnimation(Self.applePushSpring) {
                    displayedStage = newStage
                }
            }
        }
        .onChange(of: effectiveCandidatePanelOpen) { isOpen in
            if !isOpen {
                lastStableStage = stateDiagnosis.stage
            } else {
                clearEventWarning()
            }
        }
        .onChange(of: localMarked) { marked in
            guard hasStarted else { return }
            if preserveEventWarningOnce {
                preserveEventWarningOnce = false
            } else if !marked.isEmpty {
                clearEventWarning()
            }
            if !marked.isEmpty, fieldFocused, completedAllStages {
                completedAllStages = false
                practice.showsSummary = false
            }
            finishWaitIfEmpty()
        }
        .onChange(of: framedNow) { framed in
            if preserveEventWarningOnce {
                preserveEventWarningOnce = false
            } else if !framed.isEmpty {
                clearEventWarning()
            }
        }
        .onChange(of: model.practiceRefused?.time) { _ in
            guard hasStarted, !completedAllStages, let refused = model.practiceRefused else { return }
            withAnimation(.easeInOut(duration: 0.16)) {
                eventWarningTitle = refused.reason
                eventWarningDetail = "請依序按 \(lesson.keySequenceArrow) 挑成「\(lesson.target)」，框住後再連按兩下 Enter"
            }
        }
        .onChange(of: model.practiceDone?.word) { _ in
            guard hasStarted else { return }
            guard let now = model.practiceDone else {
                practice.doneIsStale = false
                if practice.summaryWaitsForField {
                    practice.summaryWaitsForField = false
                    practice.practiced = nil
                    stageBadgeCompleted = false
                    eventWarningTitle = "已取消這次記詞"
                    eventWarningDetail = "請重新框住「\(lesson.target)」再連按兩下 Enter"
                }
                return
            }
            guard !practice.doneIsStale else { return }
            transitionGeneration &+= 1
            practice.practiced = now
            practice.summaryWaitsForField = true
            clearEventWarning()
            preserveEventWarningOnce = false
            celebratingTitle = nil
            celebratingDetail = nil
            currentStage = 4
            previousStage = 4
            lastStableStage = 4
            displayedStage = 4
            withAnimation(Self.appleBadgeSpring) {
                stageBadgeCompleted = true
                successPulse = true
            }
            badgeRipple = false
            withAnimation(.easeOut(duration: 0.44)) {
                badgeRipple = true
            }
            TutorialSound.playSuccess()
            finishWaitIfEmpty()
        }
        .onChange(of: model.capture?.composing) { composing in
            guard hasStarted else { return }
            if fieldFocused, !(composing ?? "").isEmpty, completedAllStages {
                completedAllStages = false
                practice.showsSummary = false
            }
            finishWaitIfEmpty()
        }
        .onChange(of: fieldFocused) { focused in
            if focused {
                prepareKeyboardIfPracticing()
            } else {
                shiftHeld = false
            }
            if hasStarted { finishWaitIfEmpty() }
        }
        .onDisappear { leaveField() }
        .onReceive(DistributedNotificationCenter.default().publisher(
            for: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String))) { _ in
            prepareKeyboardIfPracticing()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            prepareKeyboardIfPracticing()
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: IPCStore.statusChangedNotification)) { note in
            guard (note.object as? String) == model.runDir else { return }
            retakeAppleAnswerBeforeTyping()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            if shiftHeld { shiftHeld = false }
        }
    }

    private func refreshInputState() {
        zhuyinOn = PracticeCoach.zhuyinIsOn()
        capsLockOn = CapsLockState.isOn
        shiftHeld = fieldFocused && NSEvent.modifierFlags.contains(.shift)
    }

    private func prepareKeyboardIfPracticing() {
        if hasStarted && fieldFocused && !completedAllStages {
            PracticeCoach.prepareKeyboard()
        }
        refreshInputState()
    }

    private func clearEventWarning() {
        eventWarningTitle = nil
        eventWarningDetail = nil
    }

    private func advanceWithCelebration(from oldStage: Int, to newStage: Int) {
        transitionGeneration &+= 1
        let gen = transitionGeneration
        let titles = lesson.stepTitles
        let holdStage = min(max(displayedStage, 0), Self.totalSteps - 1)
        displayedStage = holdStage
        celebratingTitle = titles[holdStage]
        celebratingDetail = "已完成這一步"
        transitionDirection = 1
        badgeRipple = false

        withAnimation(Self.appleBadgeSpring) {
            stageBadgeCompleted = true
            successPulse = true
        }
        if !reduceMotion {
            withAnimation(.easeOut(duration: 0.44)) {
                badgeRipple = true
            }
        }
        TutorialSound.playSuccess()

        let pauseDuration: TimeInterval = reduceMotion ? 0.26 : 0.52
        DispatchQueue.main.asyncAfter(deadline: .now() + pauseDuration) {
            guard transitionGeneration == gen, hasStarted, !completedAllStages else { return }
            let target = currentStage
            transitionDirection = target >= displayedStage ? 1 : -1
            withAnimation(Self.applePushSpring) {
                stageBadgeCompleted = practice.summaryWaitsForField
                badgeRipple = false
                successPulse = false
                celebratingTitle = nil
                celebratingDetail = nil
                displayedStage = target
            }
        }
    }

    private var welcomeLandingView: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)

            VStack(spacing: 28) {
                transformationShowcase
                    .opacity(heroEntered ? 1 : 0)
                    .offset(y: heroEntered ? 0 : 14)
                    .scaleEffect(heroEntered ? 1 : 0.96)
                    .animation(.spring(response: 0.55, dampingFraction: 0.82), value: heroEntered)

                VStack(spacing: 10) {
                    Text("讓我們開始練習吧")
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                        .tracking(-0.3)
                        .foregroundStyle(.primary)

                    Text("嘗試把「\(lesson.wrong)」轉為「\(lesson.target)」")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(.secondary)
                }
                .opacity(heroEntered ? 1 : 0)
                .offset(y: heroEntered ? 0 : 12)
                .animation(.spring(response: 0.55, dampingFraction: 0.84).delay(0.08), value: heroEntered)

                VStack(spacing: 12) {
                    Button {
                        beginPractice()
                    } label: {
                        HStack(spacing: 8) {
                            Text("開始練習")
                                .fontWeight(.semibold)
                            Image(systemName: "arrow.right")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(AccentButtonStyle())
                    .fixedSize()

                    if !model.phase2Running {
                        Text(notRunningMessage)
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.top, 2)
                .opacity(heroEntered ? 1 : 0)
                .offset(y: heroEntered ? 0 : 10)
                .animation(.spring(response: 0.55, dampingFraction: 0.86).delay(0.16), value: heroEntered)
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, 32)

            Spacer(minLength: 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            takeAppleAnswer()
            if reduceMotion {
                heroEntered = true
                heroPhase = 2
            } else {
                heroEntered = false
                heroPhase = 0
                DispatchQueue.main.async {
                    heroEntered = true
                }
            }
        }
        .onDisappear {
            heroEntered = false
        }
        .task(id: hasStarted) {
            guard !hasStarted, !reduceMotion else { return }
            try? await Task.sleep(nanoseconds: 450_000_000)
            while !Task.isCancelled && !hasStarted {
                withAnimation(.easeInOut(duration: 0.45)) { heroPhase = 1 }
                try? await Task.sleep(nanoseconds: 550_000_000)
                guard !Task.isCancelled && !hasStarted else { break }
                withAnimation(.spring(response: 0.48, dampingFraction: 0.78)) { heroPhase = 2 }
                try? await Task.sleep(nanoseconds: 2_200_000_000)
                guard !Task.isCancelled && !hasStarted else { break }
                withAnimation(.easeInOut(duration: 0.35)) { heroPhase = 0 }
                try? await Task.sleep(nanoseconds: 650_000_000)
            }
        }
    }

    private var transformationShowcase: some View {
        let struck = heroPhase >= 1
        let framed = heroPhase >= 2
        let wrongRed = Color(red: 0.90, green: 0.24, blue: 0.22)
        let rightGreen = Color(red: 0.16, green: 0.72, blue: 0.33)
        return HStack(spacing: 22) {
            VStack(spacing: 5) {
                Text(lesson.wrong)
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(struck ? .secondary : .primary)
                    .opacity(struck ? 0.75 : 1.0)
                    .overlay(
                        GeometryReader { geo in
                            Capsule()
                                .fill(wrongRed.opacity(0.88))
                                .frame(width: struck ? geo.size.width + 6 : 0, height: 2.2)
                                .position(x: struck ? geo.size.width / 2 : 0, y: geo.size.height / 2 + 1)
                        }
                    )
                Text("原本錯字")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.tertiary)
            }

            Image(systemName: "arrow.right")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(framed ? rightGreen : (struck ? Color.secondary : Color.secondary.opacity(0.45)))
                .offset(x: struck ? 2 : -2)
                .padding(.bottom, 16)

            VStack(spacing: 5) {
                Text(lesson.target)
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(framed ? Color(red: 0.10, green: 0.52, blue: 0.22) : .primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 5)
                    .background(
                        GeometryReader { geo in
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(rightGreen.opacity(framed ? 0.13 : 0.04))
                                .frame(width: framed ? geo.size.width : 0)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(rightGreen.opacity(framed ? 0.78 : 0.22), lineWidth: framed ? 1.6 : 1)
                    )
                    .scaleEffect(framed ? 1.03 : 1.0)
                ZhuyinFormattedText(string: lesson.readingDisplay, size: 12, weight: .regular, color: .secondary)
            }
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 22)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.025))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 1)
        )
    }

    private var activePracticeView: some View {
        let horizontalPad: CGFloat = embeddedInOnboarding ? 0 : 24
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 6) {
                    ForEach(0..<Self.totalSteps, id: \.self) { idx in
                        Capsule()
                            .fill(idx < displayedStage
                                  ? Color(red: 0.16, green: 0.72, blue: 0.33)
                                  : (idx == displayedStage
                                     ? (stageBadgeCompleted ? Color(red: 0.16, green: 0.72, blue: 0.33) : Color.accentColor)
                                     : Color.primary.opacity(0.14)))
                            .frame(width: idx == displayedStage ? 22 : 7, height: 6)
                            .animation(.spring(response: 0.32, dampingFraction: 0.8), value: displayedStage)
                            .animation(.easeInOut(duration: 0.2), value: stageBadgeCompleted)
                    }
                }
                Text("第 \(displayedStage + 1) / \(Self.totalSteps) 步")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .padding(.leading, 4)

                Spacer(minLength: 12)

                Button("重新開始", action: restartPractice)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                    .fixedSize()
            }
            .padding(.horizontal, horizontalPad)
            .padding(.top, embeddedInOnboarding ? 2 : 8)
            .padding(.bottom, 10)

            ZStack(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 0) {
                    FittedFramingDemo(lesson: lesson, lockedStage: displayedStage)
                        .padding(.horizontal, horizontalPad)
                        .padding(.bottom, 14)

                    Divider()

                    stepInstructionBlock
                        .padding(.horizontal, horizontalPad)
                        .padding(.top, 16)
                        .padding(.bottom, 12)
                }
                .id(displayedStage)
                .transition(stageSlideTransition)
            }
            .clipped()

            practiceInputField
                .padding(.horizontal, horizontalPad)
                .padding(.bottom, embeddedInOnboarding ? 4 : 16)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var stepInstructionBlock: some View {
        let info = activeInstruction
        let isWarning = info.tone == .warning
        let green = Color(red: 0.16, green: 0.72, blue: 0.33)
        let orange = Color(red: 0.88, green: 0.45, blue: 0.08)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    if stageBadgeCompleted && !isWarning && !reduceMotion {
                        Circle()
                            .stroke(green.opacity(badgeRipple ? 0 : 0.45), lineWidth: 2)
                            .frame(width: 24, height: 24)
                            .scaleEffect(badgeRipple ? 1.65 : 1.0)
                    }
                    if isWarning {
                        Circle()
                            .fill(orange)
                            .frame(width: 24, height: 24)
                        Image(systemName: "exclamationmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .transition(.scale(scale: 0.6).combined(with: .opacity))
                    } else if stageBadgeCompleted {
                        Circle()
                            .fill(green)
                            .frame(width: 24, height: 24)
                        Image(systemName: "checkmark")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(.white)
                            .transition(.scale(scale: 0.35).combined(with: .opacity))
                    } else {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 24, height: 24)
                        Text("\(displayedStage + 1)")
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .monospacedDigit()
                            .transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                }
                .scaleEffect(successPulse ? 1.12 : 1.0)
                .animation(Self.appleBadgeSpring, value: stageBadgeCompleted)
                .animation(Self.appleBadgeSpring, value: successPulse)
                .animation(.easeOut(duration: 0.2), value: isWarning)

                let highlightHoldShift = shiftHeld && !isWarning && !stageBadgeCompleted
                let highlightReleaseShift = shiftHeld && !stageBadgeCompleted
                let titleColor: Color = isWarning ? orange : (stageBadgeCompleted ? Color(red: 0.11, green: 0.55, blue: 0.24) : Color.primary)
                instructionText(info.title, baseColor: titleColor, highlightHoldShift: highlightHoldShift, highlightReleaseShift: highlightReleaseShift)
                    .font(.system(size: 18, weight: .semibold))
                    .lineLimit(1)
                    .animation(.easeOut(duration: 0.14), value: shiftHeld)

                Spacer(minLength: 8)

                if model.phase2Running && fieldFocused && !zhuyinOn {
                    Button("切換到注音") {
                        if PracticeCoach.switchToZhuyin() {
                            refreshInputState()
                            focusTrigger &+= 1
                        }
                    }
                    .buttonStyle(AccentButtonStyle())
                    .fixedSize()
                } else if !model.phase2Running && model.missingPermissions > 0, let onOpenSettings {
                    Button("前往設定") {
                        onOpenSettings()
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .fixedSize()
                }
            }
            .frame(minHeight: 28, alignment: .leading)

            let detailHighlightHoldShift = shiftHeld && !isWarning && !stageBadgeCompleted
            let detailHighlightReleaseShift = shiftHeld && !stageBadgeCompleted
            instructionText(
                info.detail,
                baseColor: isWarning ? orange.opacity(0.92) : Color.secondary,
                highlightHoldShift: detailHighlightHoldShift,
                highlightReleaseShift: detailHighlightReleaseShift
            )
                .font(.system(size: 13.5, weight: .regular))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 34)
                .frame(minHeight: 20, alignment: .topLeading)
                .animation(.easeOut(duration: 0.14), value: shiftHeld)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func instructionText(_ content: String, baseColor: Color, highlightHoldShift: Bool, highlightReleaseShift: Bool) -> Text {
        if highlightReleaseShift, let range = content.range(of: "放開 Shift") {
            let red = Color(red: 0.88, green: 0.22, blue: 0.20)
            let before = String(content[..<range.lowerBound])
            let match = String(content[range])
            let after = String(content[range.upperBound...])
            return Text(before).foregroundColor(baseColor)
                + Text(match).foregroundColor(red)
                + Text(after).foregroundColor(baseColor)
        }
        if highlightHoldShift, let range = content.range(of: "按住 Shift") {
            let green = Color(red: 0.16, green: 0.72, blue: 0.33)
            let before = String(content[..<range.lowerBound])
            let match = String(content[range])
            let after = String(content[range.upperBound...])
            return Text(before).foregroundColor(baseColor)
                + Text(match).foregroundColor(green)
                + Text(after).foregroundColor(baseColor)
        }
        return Text(content).foregroundColor(baseColor)
    }

    private var practiceInputField: some View {
        let isWarning = activeInstruction.tone == .warning
        let borderColor: Color = {
            if isWarning { return Color(red: 0.88, green: 0.45, blue: 0.08) }
            if successPulse || stageBadgeCompleted { return Color(red: 0.16, green: 0.72, blue: 0.33) }
            return .clear
        }()
        let placeholderText: String = {
            if !model.phase2Running { return "等待 Zyfixer 就緒⋯" }
            if fieldFocused && !zhuyinOn { return "沒能自動切到蘋果注音⋯" }
            if fieldFocused && capsLockOn && !practice.summaryWaitsForField { return "沒能自動關掉 Caps Lock⋯" }
            return displayedStage == 0 ? "打出「\(lesson.wrong)」⋯" : "在這裡練習⋯"
        }()
        return PracticeField(
            placeholder: placeholderText,
            enabled: model.phase2Running,
            candidatePanelOpen: effectiveCandidatePanelOpen,
            logReadUpTo: model.capture?.logReadUpTo ?? 0,
            clearTrigger: clearTrigger,
            focusTrigger: focusTrigger,
            onCompositionChange: { marked, cursor, framed in
                if marked.isEmpty {
                    lessonJudged = false
                } else if !lessonJudged, let judged = PracticeLesson.judged(typed: marked, zhuyin: captureZhuyin(of: marked)) {
                    lessonJudged = true
                    if practice.lesson != judged {
                        note("練習框打出「\(marked)」，跟出題時蘋果注音的答案不一樣，改練把「\(judged.wrong)」挑成「\(judged.target)」")
                        practice.lesson = judged
                    }
                }
                localMarked = marked
                localCursor = cursor
                localFramed = framed
            },
            onFieldEvent: { event in
                handleFieldEvent(event)
            }
        ) { focused in
            fieldFocused = focused
            model.practiceFocused(focused)
        }
        .frame(height: 38)
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(borderColor, lineWidth: borderColor == .clear ? 0 : 2)
                .allowsHitTesting(false)
        )
        .animation(.easeOut(duration: 0.2), value: successPulse)
        .animation(.easeOut(duration: 0.2), value: isWarning)
    }

    private var completionView: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)

            VStack(spacing: 22) {
                ZStack {
                    Circle()
                        .fill(Color(red: 0.16, green: 0.72, blue: 0.33).opacity(0.14))
                        .frame(width: 72, height: 72)
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 46))
                        .foregroundStyle(Color(red: 0.16, green: 0.72, blue: 0.33))
                }

                VStack(spacing: 8) {
                    Text("練習完成")
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                    Text(embeddedInOnboarding
                         ? "你已成功把「\(lesson.wrong)」轉為「\(practice.practiced?.word ?? lesson.target)」。Zyfixer 會常駐在選單列，之後打字照同樣步驟操作就會自動記住新詞。"
                         : "你已成功把「\(lesson.wrong)」轉為「\(practice.practiced?.word ?? lesson.target)」。實際打字時照同樣步驟操作，Zyfixer 就會自動記住新詞（練習不會寫入詞庫）。")
                        .font(.system(size: 14.5))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 10) {
                    if !embeddedInOnboarding {
                        Button("回到主頁") {
                            leaveField()
                            hasStarted = false
                            completedAllStages = false
                            onReturnHome()
                        }
                        .buttonStyle(SecondaryButtonStyle())
                        .fixedSize()
                    }

                    if embeddedInOnboarding {
                        Button("重新練習", action: restartPractice)
                            .buttonStyle(SecondaryButtonStyle())
                            .fixedSize()
                        Button("結束教學") {
                            leaveField()
                            onFinish?()
                        }
                        .buttonStyle(GreenButtonStyle())
                        .fixedSize()
                    } else {
                        Button("再練習一次", action: restartPractice)
                            .buttonStyle(GreenButtonStyle())
                            .fixedSize()
                    }
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: 460)
            .padding(.horizontal, 32)
            .opacity(completionEntered ? 1 : 0)
            .scaleEffect(completionEntered ? 1 : 0.96)
            .animation(.easeOut(duration: 0.2), value: completionEntered)

            Spacer(minLength: 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if reduceMotion {
                completionEntered = true
            } else {
                completionEntered = false
                DispatchQueue.main.async { completionEntered = true }
            }
        }
        .onDisappear {
            completionEntered = false
        }
    }

    private func takeAppleAnswer() {
        guard model.phase2Running, let asked = PracticeLesson.askedApple(runDir: model.runDir) else {
            practice.lesson = .default
            note("出題時沒有蘋果注音的答案（抓字程式沒在跑或還沒算好），先照出廠的「\(PracticeLesson.default.wrong) → \(PracticeLesson.default.target)」，打出來的字不一樣時再換")
            return
        }
        if practice.lesson != asked.lesson { practice.lesson = asked.lesson }
    }

    private func retakeAppleAnswerBeforeTyping() {
        let beforeTyping = !hasStarted
            || (!completedAllStages && !practice.showsSummary && !practice.summaryWaitsForField
                && displayedStage == 0 && localMarked.isEmpty && !lessonJudged)
        guard beforeTyping, model.phase2Running, let asked = PracticeLesson.askedApple(runDir: model.runDir),
              asked.lesson != practice.lesson else { return }
        note("出題後蘋果注音的答案變成「\(asked.answer)」，還沒開始打，改練把「\(asked.lesson.wrong)」挑成「\(asked.lesson.target)」")
        practice.lesson = asked.lesson
        clearEventWarning()
    }

    private func note(_ line: String) {
        writeQuietly("［使用教學］\(line)\n", to: STDERR_FILENO)
    }

    private func beginPractice() {
        takeAppleAnswer()
        transitionGeneration &+= 1
        clearTrigger &+= 1
        focusTrigger &+= 1
        completionEntered = false
        refreshInputState()
        transitionDirection = 1
        withAnimation(Self.applePushSpring) {
            hasStarted = true
            currentStage = 0
            displayedStage = 0
            lastStableStage = 0
            previousStage = 0
            lessonJudged = false
            stageBadgeCompleted = false
            badgeRipple = false
            celebratingTitle = nil
            celebratingDetail = nil
            completedAllStages = false
            practice.showsSummary = false
            successPulse = false
            clearEventWarning()
            preserveEventWarningOnce = false
            localMarked = ""
            localCursor = 0
            localFramed = ""
            practice.practiced = nil
            practice.summaryWaitsForField = false
            practice.doneIsStale = model.practiceDone != nil
        }
    }

    private func restartPractice() {
        beginPractice()
    }

    private func finishWaitIfEmpty() {
        guard practice.summaryWaitsForField, !completedAllStages else { return }
        if fieldFocused, !localMarked.isEmpty { return }
        practice.summaryWaitsForField = false
        practice.showsSummary = true
        clearEventWarning()
        transitionDirection = 1
        withAnimation(Self.applePushSpring) {
            completedAllStages = true
        }
        TutorialSound.playSuccess()
    }

    private func leaveField() {
        fieldFocused = false
        shiftHeld = false
        model.practiceFocused(false)
    }

    private func handleFieldEvent(_ event: PracticeFieldEvent) -> Bool {
        if !effectiveCandidatePanelOpen {
            switch event {
            case .arrowWithoutShift("↓"), .space(candidatePanelOpen: false):
                cursorWhenPanelOpened = localMarked.isEmpty ? nil : localCursor
            default:
                break
            }
        }
        if case .capsLockChanged(let isOn) = event {
            if isOn { prepareKeyboardIfPracticing() } else { refreshInputState() }
            if !capsLockOn { clearEventWarning() }
            return false
        }
        if case .shiftChanged(let isHeld) = event {
            withAnimation(.easeOut(duration: 0.14)) {
                shiftHeld = isHeld
            }
            return false
        }
        refreshInputState()
        guard hasStarted, !completedAllStages else { return false }

        let outcome = PracticeCoach.handleEvent(event, snapshot: currentSnapshot)
        if outcome.shouldClearField {
            clearTrigger &+= 1
        }
        if let warnTitle = outcome.warningTitle {
            preserveEventWarningOnce = outcome.preserveAcrossRipple
            withAnimation(.easeInOut(duration: 0.16)) {
                eventWarningTitle = warnTitle
                eventWarningDetail = outcome.warningDetail
            }
        } else if outcome.clearsEventWarning {
            preserveEventWarningOnce = false
            if eventWarningTitle != nil {
                withAnimation(.easeInOut(duration: 0.16)) {
                    clearEventWarning()
                }
            }
        }
        return outcome.intercept
    }

    private var notRunningMessage: String {
        if model.missingPermissions > 0 { return "請先到「設定」開啟「輔助使用」與「注音詞庫資料夾」。" }
        return model.fromApp ? "Zyfixer 啟動中，稍候幾秒即可開始練習。" : "請先啟動 Zyfixer 再進行練習。"
    }
}

private struct AppleSlideModifier: ViewModifier {
    let offsetX: CGFloat
    let scale: CGFloat
    let opacity: Double

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale)
            .offset(x: offsetX)
            .opacity(opacity)
    }
}
