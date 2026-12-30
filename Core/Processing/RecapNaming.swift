import Foundation

enum RecapNaming {
    static let rules = """
    WHO IS SPEAKING
    \(speakers) \(unlabelled) A line marked [non-person ...] is sound the owner marked as not a person; use it only when deciding the kind of recording.
    Voice labels are usually right but can be wrong, especially on phone calls. When a line's words plainly cannot belong to its label (for example it is labelled as someone else but speaks in the first person about the owner's own life), go by the words. When you cannot tell who said something, write "someone". Never move a statement onto a named person without evidence in the words.
    \(naming)
    """
    /// What a speaker label before a line's words means, said once: interpolated into `rules` (the cloud
    /// prompts) and into the device prompt (`LocalExtractionContract`, prompt 7), so both read "Me" as the owner.
    static let speakers = """
    A transcript line may start with who spoke, recognized by voice: "Me" is the owner, a name is a person the owner has identified, and "Voice N" is a voice not yet named.
    """
    /// ULB1: what a line without a speaker label means, said once. Interpolated into `rules`, so every
    /// prompt that explains the labels says it too. The input says when no line has a label at all
    /// (`ExtractionInputBuilder.noSpeakerLabels`).
    static let unlabelled = """
    A line with no speaker label is a voice the phone could not identify, which may be the owner or anyone else; do not assume it is the owner.
    """
    /// How people are named in anything written for the owner. Shared by every prompt that writes
    /// about the owner's conversations, so a naming correction lands everywhere at once.
    static let naming = """
    In everything you write: the owner is "you"; an identified person is their name exactly as SPEAKERS or PEOPLE spells it; anyone else is "someone" or a role the words themselves give ("the pharmacist"). Do not write a voice label, and do not guess how people are related.
    """
    /// TRV1: secrets and payment numbers never appear in anything written for the owner. Shared by
    /// the recap (cloud and device) and the full write-up, so the rule lands everywhere at once.
    static let privateDetails = """
    Never write a password, passcode, PIN, a security, entry or verification code, or any digits of a payment card, bank or account number, not even the last few, anywhere in what you write, quoted evidence included. When it matters that one was given, say so without it ("you read out your card number").
    """
    /// R179: one plain description of the reader, shared by the recap and the full write-up.
    static let audience = """
    WHO YOU ARE WRITING FOR
    The reader is well educated and wants notes they can act on: precise, educated and specific, never filler or a retelling. Length follows substance: a short exchange gets a line or two; a long talk, lesson or meeting with real content gets a full account of its argument, evidence and conclusions. Keep the specifics a careful note-taker keeps: names, numbers, dates, and every source cited (a passage, book, paper, law, product or website) with its reference exactly as given.
    """
    /// What each `classification` means, said once: the recap prompt (`ExtractionContract`, after WHAT KIND OF
    /// RECORDING) and the separate decision step (`RecapDecisionContract`) read the same definitions, so the two
    /// can never disagree on what a conversation is.
    static let recordingKinds = """
    classification is one of:
    - conversation: the owner talking with people (in person or on a call), dictating a note or memo worth keeping for themself or for someone, or attending something in person (a church service, class, talk, ceremony, appointment or meeting), even if the owner never speaks and even if it includes music. Speaking to an AI assistant, voice assistant or coding agent is not talking with people.
    - media: something played from a device: TV, radio, a video, a podcast, music, or an AI or voice assistant reading its answers aloud.
    - background: noise, silence, or other people's talk the owner is not part of.
    - brief: a greeting or a sentence or two with nothing worth keeping.
    - alone: no person takes part: the owner talking to themself with nothing worth keeping, or giving spoken instructions to an AI assistant, voice assistant or coding agent (a prompt, feedback or a task for it).
    When unsure, use conversation. When all speech is marked non-person, use media if any of it is media, otherwise background.
    """
    /// What each signal level means, said once (prompt 35): the recap prompt's SIGNAL and the decision step's prompt and
    /// score criteria (`RecapDecisionContract`) read the same words, so they can never judge by different rules.
    static let signalHigh = """
    it changes what the owner or the owner's family will do soon (an appointment, a meeting, a plan made with someone), brings real news about the health, growth, work or schooling of the owner or the owner's family (a diagnosis, a doctor's advice, a symptom to watch, a child's milestone), or settles something the owner will act on.
    """
    static let signalLow = """
    everyday life: chatter at home or out, meals and chores, being tired or under the weather, errands, shopping, prices and deals, investments and market swings, and holiday or party preparations; a recording made of these is low even when it is long or names times, prices and small choices.
    """
    static let signalNormal = """
    everything else. A recording with any part that would be high, however short, is never low: it is normal at least.
    """
}
