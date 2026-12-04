import SwiftUI

/// Recipient input section with chips, text input, and autocomplete
/// Extracted from ComposeView for better separation of concerns
struct RecipientInputSection: View {
    enum Style {
        case standard
        case iMessage
    }

    @ObservedObject var viewModel: ComposeViewModel
    var focusedField: FocusState<ComposeView.FocusField?>.Binding
    let bodyFocusBridge: ReplyFieldFocusBridge
    @Binding var recipientRowHeight: CGFloat
    let showSubjectField: Bool
    let style: Style
    let autocompleteTopInset: CGFloat
    let onContactButtonTapped: (() -> Void)?

    private var isIMessageStyle: Bool {
        style == .iMessage
    }

    var body: some View {
        recipientInputRow
            .onChange(of: focusedField.wrappedValue) { previous, current in
                if previous == .recipient && current != .recipient {
                    viewModel.addRecipientFromInput()
                }
            }
    }

    // MARK: - Recipient Input Row

    @ViewBuilder
    private var recipientInputRow: some View {
        Group {
            if style == .iMessage {
                iMessageRecipientRow
            } else {
                standardRecipientRow
            }
        }
        .frame(minHeight: isIMessageStyle ? 62 : 44)
        .background(
            GeometryReader { geo in
                Color.clear.onAppear {
                    recipientRowHeight = geo.size.height
                }
                .onChange(of: geo.size.height) { _, newHeight in
                    recipientRowHeight = newHeight
                }
            }
        )
        .background(isIMessageStyle ? Color.clear : Color.systemBackground)
        .contentShape(Rectangle())
        .onTapGesture {
            focusedField.wrappedValue = .recipient
        }
    }

    private var standardRecipientRow: some View {
        HStack(spacing: 8) {
            Text("To:")
                .foregroundColor(.secondary)
                .padding(.leading, 16)

            recipientInputContent
                .padding(.trailing, 16)
        }
    }

    private var iMessageRecipientRow: some View {
        HStack(spacing: 8) {
            Text("To:")
                // The system's body size, as iMessage's: 17 points on the iPhone at the
                // default text size, with Dynamic Type beyond it, and 13 on the Mac (Kevin,
                // 2026-12-01: a fixed 18 read too large, most of all on the Mac).
                .font(.body)
                .foregroundColor(Color.systemGray)

            recipientInputContent

            if onContactButtonTapped != nil {
                addContactButton
            }
        }
        // At least the row's 52 points, taller where a larger text size needs it: a fixed
        // height clipped the scaled field.
        .frame(minHeight: 52)
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .background(
            Capsule()
                .fill(Color.systemGray6)
        )
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var recipientInputContent: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(viewModel.recipients) { recipient in
                    RecipientChip(
                        recipient: recipient,
                        onRemove: {
                            withAnimation(.easeOut(duration: 0.2)) {
                                viewModel.removeRecipient(recipient)
                            }
                        }
                    )
                }

                TextField("", text: $viewModel.recipientInput)
                    .textFieldStyle(.plain)
                    .focused(focusedField, equals: .recipient)
                    .emailAddressTextInput()
                    .autocorrectionDisabled()
                    // The body size, as the To label beside it and the chips before it.
                    .font(.body)
                    .foregroundStyle(
                        focusedField.wrappedValue != .recipient && viewModel.recipientManager.pendingInput == .notAnAddress
                            ? Color.red : .primary
                    )
                    .tint(Color.systemBlue)
                    .frame(minWidth: isIMessageStyle ? 80 : 120)
                    .onSubmit {
                        viewModel.addRecipientFromInput()
                        if showSubjectField {
                            focusedField.wrappedValue = .subject
                        } else {
                            #if os(macOS)
                            if isIMessageStyle {
                                bodyFocusBridge.requestFocus(true)
                                return
                            }
                            #endif
                            focusedField.wrappedValue = .body
                        }
                    }
                    .onChange(of: viewModel.recipientInput) { _, newValue in
                        if newValue.hasSuffix(",") || newValue.hasSuffix(" ") {
                            let trimmed = String(newValue.dropLast())
                            if !trimmed.isEmpty {
                                viewModel.recipientInput = trimmed
                                viewModel.addRecipientFromInput()
                            } else {
                                viewModel.recipientInput = ""
                            }
                        } else {
                            viewModel.searchContacts(query: newValue)
                        }
                    }
            }
            .padding(.vertical, 8)
        }
    }

    private var addContactButton: some View {
        Button {
            onContactButtonTapped?()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 18, weight: .regular))
                .foregroundColor(.primary)
                .frame(width: 36, height: 36)
                .background(
                    Circle()
                        .fill(Color.systemGray5)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add contact")
    }

    // MARK: - Autocomplete Overlay

    @ViewBuilder
    var autocompleteOverlay: some View {
        if viewModel.showAutocomplete && !viewModel.autocompleteContacts.isEmpty {
            VStack(spacing: 0) {
                Color.clear.frame(height: autocompleteTopInset + recipientRowHeight)
                autocompleteList
            }
        }
    }

    @ViewBuilder
    private var autocompleteList: some View {
        VStack(spacing: 0) {
            Divider()

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(viewModel.autocompleteContacts, id: \.primaryEmail) { contact in
                        Button {
                            viewModel.selectContact(contact)
                        } label: {
                            AutocompleteContactRow(contact: contact)
                        }
                        .buttonStyle(.plain)
                        .background(Color.systemBackground)

                        AutocompleteContactRowDivider()
                    }
                }
            }
            .background(Color.systemBackground)
        }
        .background(Color.systemBackground)
        .shadow(color: .black.opacity(0.1), radius: 4, y: 2)
    }
}
