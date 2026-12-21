import MastodonAPI
import ReadReadModel
import ReadReadSync
import SwiftUI

/// Editing one of the reader's own Mastodon posts.
///
/// Presented from the shell, like the reply composer, so a refresh cannot take the sheet away with
/// the row it was opened from. Its text, content warning and language can be changed; everything
/// else about the post — its media, its visibility, what it answers — stays as it is.
struct EditPostSheet: View {

    let draft: StatusComposer.EditDraft

    @Environment(AppServices.self) private var services
    @Environment(\.dismiss) private var dismiss

    /// Where loading the post has got to. The fields are only shown once it has arrived: they
    /// start from what the author typed, which the stored row does not hold.
    private enum Phase {
        case loading
        case loaded(StatusInteractions.EditablePost)
        case failed(String)
    }

    @State private var phase = Phase.loading
    @State private var text = ""
    @State private var spoilerText = ""
    @State private var showsContentWarning = false
    @State private var language: String?
    @State private var isSaving = false

    var body: some View {
        NavigationStack {
            Form {
                switch phase {
                case .loading:
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                case .failed(let message):
                    Text(message)
                        .foregroundStyle(.secondary)
                case .loaded(let post):
                    ComposerTextSection(
                        label: Self.fieldLabel,
                        prompt: "Write a post…",
                        text: $text,
                        spoilerText: $spoilerText,
                        showsContentWarning: $showsContentWarning
                    )

                    Section {
                        ComposerLanguagePicker(
                            selection: $language,
                            suggested: [post.language],
                            allowsAutomatic: post.language == nil
                        )
                    } footer: {
                        // Worth saying before the fact: Mastodon keeps every version, and anyone who
                        // can see the post can open them.
                        Text("Everyone who can see the post can also see its earlier versions.")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Edit Post")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(!canSave)
                }
            }
        }
        // The same size as the reply composer, for the same reason.
        .frame(minWidth: 420, minHeight: 360)
        .task { await load() }
    }

    private var post: StatusInteractions.EditablePost? {
        if case .loaded(let post) = phase { return post }
        return nil
    }

    /// What would be saved, as the instance would receive it.
    private var edit: StatusInteractions.Edit {
        StatusInteractions.Edit(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            spoilerText: showsContentWarning ? spoilerText.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            language: language
        )
    }

    /// Whether there is a change to save.
    ///
    /// As with a reply, the length is left to the instance; see `ReplyComposerSheet.canSend`. A post
    /// with media may lose its text, since the media are still something to show.
    private var canSave: Bool {
        guard !isSaving, let post else { return false }
        let edit = edit
        guard !edit.text.isEmpty || !post.mediaIDs.isEmpty else { return false }
        return edit.text != post.text.trimmingCharacters(in: .whitespacesAndNewlines)
            || edit.spoilerText != post.spoilerText.trimmingCharacters(in: .whitespacesAndNewlines)
            || edit.language != post.language
    }

    private func load() async {
        guard case .loading = phase else { return }
        switch await services.editablePost(
            statusID: draft.statusID,
            statusURL: draft.statusURL,
            as: draft.author,
            isOwningAccount: draft.isOwningAccount
        ) {
        case .success(let post):
            text = post.text
            spoilerText = post.spoilerText
            showsContentWarning = !post.spoilerText.isEmpty
            language = post.language
            phase = .loaded(post)
        case .failure(let failure):
            phase = .failed(failure.message)
        }
    }

    private func save() {
        guard let post else { return }
        isSaving = true
        let edit = edit

        Task {
            let failure = await services.edit(edit, of: post, item: draft.item, as: draft.author)
            isSaving = false
            // Only on success, as with a reply: a failure is raised at the window, and the edited
            // text stays here to try again.
            if failure == nil { dismiss() }
        }
    }

    /// Its own key, like the reply composer's: the field names the thing being written.
    private static let fieldLabel = LocalizedStringResource("Post (field label)", defaultValue: "Post")
}
