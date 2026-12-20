// expect: 'State' is inaccessible due to 'private' protection level
// A shown list built outside the answer to its request (#370).
private func forge(_ token: Token, _ reply: Reply) {
    _ = CandidateDisplay.State.shown(CandidateDisplay.Shown(token: token, list: ListID(1), reply: reply))
}
