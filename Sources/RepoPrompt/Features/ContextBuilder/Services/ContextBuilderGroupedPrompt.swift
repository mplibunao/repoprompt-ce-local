enum ContextBuilderGroupedPrompt {
    private static let citations = """
    Cite each important factual claim with one or more tool-ready `path:start-end` references drawn from the frozen Context Builder evidence. Label each cited claim as a direct observation or an inference. For an inference, identify and cite the supporting observations. Ground important recommendations in those cited claims.
    """

    private static let review = """
    Review the frozen package independently. Check the task's exact requirements against observed evidence.
    Treat command and test output as stronger evidence than claims of success, and flag unresolved errors or failed verification.
    Report concrete correctness, regression, state-safety, and test gaps with file references. Do not synthesize other Oracle answers.
    """

    static func prepare(mode: HeadlessMode, prompt: String, oracleCount: Int) -> String {
        guard oracleCount > 1 else { return prompt }

        switch mode {
        case .plan:
            return "\(prompt)\n\n\(citations)"
        case .review:
            return "\(prompt)\n\n\(review)\n\n\(citations)"
        case .chat:
            return prompt
        }
    }
}
