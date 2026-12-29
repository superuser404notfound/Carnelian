import NetBirdKit
import SwiftUI

/// The groups to choose from, in the order they are given. The server lets nobody choose All, so where it cannot be
/// chosen leave it out, or it shows and does nothing.
struct GroupPicker: View {
    let groups: [NetBirdGroup]
    @Binding var chosen: Set<NetBirdGroup.ID>

    init(groups: [NetBirdGroup], chosen: Binding<Set<NetBirdGroup.ID>>) {
        self.groups = groups
        _chosen = chosen
    }

    var body: some View {
        Card {
            LazyVStack(spacing: 0) {
                ForEach(groups) { group in
                    if group.id != groups.first?.id { RowSeparator() }
                    let isChosen = chosen.contains(group.id)
                    ChoiceRow(isChosen: isChosen) {
                        if isChosen { chosen.remove(group.id) } else { chosen.insert(group.id) }
                    } content: {
                        Text(name: group.displayName)
                    }
                    .disabled(group.isAll)
                }
            }
        }
    }
}
