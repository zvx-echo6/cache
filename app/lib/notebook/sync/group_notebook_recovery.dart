/// The narrow boundary to Recently deleted. Implementations must retain
/// contents and compare [GroupNotebookDelete.expectedEntries] atomically.
enum GroupNotebookDeleteKind { notebook, entry }

typedef GroupNotebookAttribution = ({String memberId, String memberName, String groupId, String groupName});

class GroupNotebookDelete {
  const GroupNotebookDelete({
    required this.id,
    required this.kind,
    required this.attribution,
    required this.expectedEntries,
  });

  final String id;
  final GroupNotebookDeleteKind kind;
  final GroupNotebookAttribution attribution;
  final Map<String, int> expectedEntries;
}

typedef GroupNotebookHeldBatch = ({String key, String? incomingDeleteActivity, String incomingDeleteLog});

/// A missing adapter leaves the signed marker queued for another pass.
typedef HoldGroupNotebookDelete = Future<GroupNotebookHeldBatch> Function(GroupNotebookDelete request);
