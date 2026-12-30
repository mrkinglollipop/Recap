"""The server's naming rule against the phone's own cases (contract 4.4, `SpeakerStore.match`, `VoiceQuality`).

Each test below is a phone test's input and expectation, ported: the phone file and test name are in the docstring.
Vectors are built as the phone's helpers build them, in 32-bit floats; profile samples go through half floats as the
phone stores them (`VoiceMath.encode`). Turns go in as `SpeakerStore.NewTurn` would (raw floats), so the server's
`_prepare` does what `commit` does before `match`. Where a phone test inserts rows directly (no `commit`), the turns
here are laid out so `commit`'s marking gives the same rows (noted on the test).
"""
import math

import pytest

from recap_server.processing import voice_quality as vq
from recap_server.processing import voices
from recap_server.processing.voices import Profile, match_batches

DIM = 256


def vector(axis, toward=None, cosine=1.0):
    """`SpeakerDiarizationTests.vector` / `RS1MixedSpeakerTests.vector`."""
    v = [0.0] * DIM
    c = vq.f32(cosine)
    v[axis] = c
    if toward is not None:
        v[toward] = vq.f32(math.sqrt(vq.f32(1 - vq.f32(c * c))))
    return v


def parts(values):
    """`VoiceRunnerUpTests.vector([axis: value])`."""
    v = [0.0] * DIM
    for axis, value in values.items():
        v[axis] = vq.f32(value)
    return v


def suggestion_vector(cosine, axis=1):
    """`VoiceSuggestionTests.vector`."""
    v = [0.0] * DIM
    c = vq.f32(cosine)
    v[0] = c
    v[axis] = vq.f32(math.sqrt(vq.f32(1 - vq.f32(c * c))))
    return v


def stored(v):
    return vq.decode(vq.encode(v))


def profile(key, person, positives=(), negatives=(), rejected=(), centroid=None):
    """A profile as `SpeakerStore.profiles(db)` computes it from half-float sample rows."""
    if centroid is None:
        centroid = vq.centroid([(stored(v), w) for v, w in positives])
    return Profile(key, person, centroid, [stored(n) for n in negatives], rejected)


def turn(label, start, seconds, embedding, **extra):
    return {'start_ms': start, 'end_ms': start + int(seconds * 1000), 'label': label, 'embedding': embedding, **extra}


def batch(turns, start=None):
    return {'batch_start_ms': turns[0]['start_ms'] if start is None else start, 'turns': turns}


def named(profiles, *batches, segment_uid=None):
    return {(n['batch_start_ms'], n['start_ms']): n for n in match_batches(profiles, list(batches), segment_uid)}


# -- SpeakerStore.match ----------------------------------------------------------------------------------------------

def test_a_short_turn_keeps_the_batch_voices_name():
    """VR2 (VoiceRunnerUpTests.testAShortTurnKeepsTheBatchVoicesName): the batch voice decides; a noisy turn that scores
    close to another profile on its own is still named after the group, with its own score as its confidence."""
    ann = profile('1', '1', [(parts({0: 1}), 1)])
    ben = profile('2', '2', [(parts({1: 1}), 1)], negatives=[parts({2: 1})])
    t1, t2 = parts({0: 0.65, 1: 0.62, 3: 0.44}), parts({0: 0.7, 2: 0.714})
    result = named([ann, ben], batch([turn('S1', 0, 8, t1), turn('S1', 10_000, 8, t2)]))
    assert result[(0, 10_000)]['person_key'] == '1'
    assert result[(0, 0)]['person_key'] == '1', 'the group named Ann, so the unclear turn is Ann too'
    assert result[(0, 0)]['confidence'] < result[(0, 10_000)]['confidence'], 'its confidence is its own score'


def test_ambiguous_or_weak_matches_stay_unknown():
    """SpeakerDiarizationTests.testAmbiguousOrWeakMatchesStayUnknown."""
    dan = profile('1', '1', [(vector(0), 10)])
    bob = profile('2', '2', [(vector(1), 10)])
    between = [0.0] * DIM
    between[0] = between[1] = vq.f32(0.7)
    result = named([dan, bob], batch([turn('S1', 100_000, 12, between), turn('S2', 112_000, 12, vector(3))]))
    assert result == {}


def test_a_correction_moves_the_match():
    """SpeakerDiarizationTests.testCorrectionMovesTheMatch, the third batch: Dan has Bob's voice as a counter-example
    (and a rejection on the second batch's turn), Bob is enrolled from it."""
    second = vector(0, toward=1, cosine=0.7)
    dan = profile('1', '1', [(vector(0), 10)], negatives=[second],
                  rejected=[{'segment_uid': 'b', 'start_ms': 100_000, 'end_ms': 112_000}])
    bob = profile('2', '2', [(second, 10)])
    third = batch([turn('S1', 200_000, 12, vector(0, toward=1, cosine=0.69)),
                   turn('S2', 212_000, 12, vector(0, toward=2, cosine=0.98))])
    result = named([dan, bob], third, segment_uid='c')
    assert result[(200_000, 200_000)]['person_key'] == '2'
    assert result[(200_000, 212_000)]['person_key'] == '1'


def test_matching_is_at_or_above_the_bar_in_32_bit_floats():
    """`best.score >= tuning.matchThreshold`: a cosine that is exactly the bar in Float names the voice; one float
    below does not. Double precision would put this exact case below the bar."""
    at_bar = Profile('1', '1', [vq.f32(0.6), vq.f32(0.8)] + [0.0] * (DIM - 2), [])
    assert vq.cosine(vq.Vector(stored(vector(0))), at_bar.centroid) == vq.MATCH_THRESHOLD
    one_below = [vq.f32(0.6), vq.f32(0.8)] + [0.0] * (DIM - 2)
    one_below[0] = 0.5999999642372131  # The float just under 0.6.
    below = Profile('1', '1', one_below, [])
    assert vq.cosine(vq.Vector(stored(vector(0))), below.centroid) < vq.MATCH_THRESHOLD
    assert named([at_bar], batch([turn('S1', 0, 12, vector(0))]))[(0, 0)]['confidence'] == vq.MATCH_THRESHOLD
    assert named([below], batch([turn('S1', 0, 12, vector(0))])) == {}
    double = 0.6000000238418579 / math.sqrt(0.6000000238418579 ** 2 + 0.800000011920929 ** 2)
    assert double < vq.MATCH_THRESHOLD, 'the case is one double arithmetic would decide the other way'


def test_the_margin_over_the_next_voice_is_required():
    """`best - second >= margin` for the batch voice."""
    ann = profile('1', '1', [(vector(0), 10)])
    close = profile('2', '2', [(vector(0, toward=1, cosine=0.95), 10)])
    far = profile('2', '2', [(vector(0, toward=1, cosine=0.5), 10)])
    voice = vector(0, toward=2, cosine=0.9)
    assert named([ann, close], batch([turn('S1', 0, 12, voice)])) == {}, 'Ann and her near twin are too close to call'
    assert named([ann, far], batch([turn('S1', 0, 12, voice)]))[(0, 0)]['person_key'] == '1'


def test_a_counter_example_at_or_above_the_match_blocks_it():
    """`negative >= score` drops a profile from the batch voice; VR2: once the voice is matched, a short turn leaning
    toward the counter-example keeps the voice's name."""
    target = vector(0, toward=1, cosine=0.8)
    ann = profile('1', '1', [(vector(0), 10)], negatives=[target])
    assert named([ann], batch([turn('S1', 0, 12, target)])) == {}
    # The batch voice clears the counter-example; one short turn sits closer to it than to Ann on its own.
    ann = profile('1', '1', [(vector(0), 10)], negatives=[vector(1)])
    clear, leaning = vector(0, toward=2, cosine=0.99), vector(0, toward=1, cosine=0.7)
    result = named([ann], batch([turn('S1', 0, 12, clear), turn('S1', 12_000, 12, clear), turn('S1', 24_000, 2, leaning)]))
    assert set(result) == {(0, 0), (0, 12_000), (0, 24_000)}


def test_a_competitor_closer_to_its_own_counter_example_does_not_block_a_turn():
    """Per turn, a competitor counts only if none of its own negatives is at or above its value for the turn."""
    voice = vector(0, toward=2, cosine=0.9)
    ann = profile('1', '1', [(vector(0), 10)])
    ben = profile('2', '2', [(vector(0, toward=2, cosine=0.88), 10)], negatives=[voice])
    assert vq.cosine(vq.Vector(stored(voice)), ben.centroid) > vq.cosine(vq.Vector(stored(voice)), ann.centroid)
    result = named([ann, ben], batch([turn('S1', 0, 12, voice)]))
    assert result[(0, 0)]['person_key'] == '1', 'Ben sits closer, but on his own "not Ben" example'


def test_a_profile_with_no_centroid_is_never_a_candidate():
    empty = Profile('1', '1', None, [])
    assert named([empty], batch([turn('S1', 0, 12, vector(0))])) == {}


def test_a_rejected_person_is_not_eligible_for_that_voice():
    """Gate 3: a negative name correction prevents that name on any voice overlapping the corrected turn."""
    dan = profile('1', '1', [(vector(0), 10)], rejected=[{'segment_uid': 'a', 'start_ms': 5_000, 'end_ms': 6_000}])
    voice = batch([turn('S1', 0, 12, vector(0, toward=1, cosine=0.95))])
    assert named([dan], voice, segment_uid='a') == {}
    assert named([dan], voice, segment_uid='other')[(0, 0)]['person_key'] == '1', 'another segment is another turn'


def test_a_non_person_profile_matches_as_a_suppression():
    """A TV profile (`person_id` NULL) wins like any profile; the phone records it as suppressed, not named."""
    tv = profile('9', None, [(vector(5), 10)])
    result = named([tv], batch([turn('S1', 0, 12, vector(5, toward=6, cosine=0.95))]))
    assert result[(0, 0)]['person_key'] is None and result[(0, 0)]['profile_key'] == '9'


def test_groups_the_owner_decided_are_skipped():
    """Gate 2 (stage 3 inputs): an owner tag or an owner's suppression anywhere in the batch voice."""
    ann = profile('1', '1', [(vector(0), 10)])
    voice = vector(0, toward=1, cosine=0.95)
    owner = batch([turn('S1', 0, 12, voice, person_key='2', assignment='owner'), turn('S1', 12_000, 12, voice)])
    assert named([ann], owner) == {}
    suppressed = batch([turn('S1', 0, 12, voice, suppression_owned=True), turn('S1', 12_000, 12, voice)])
    assert named([ann], suppressed) == {}


# -- commit's marking before match: mixed clips and non-person labels -------------------------------------------------

def test_a_brief_backchannel_does_not_make_the_long_turn_mixed():
    """PPL3VoiceEvidenceTests.testAuditBriefBackchannelDoesNotMakeTheLongTurnMixed."""
    kai = profile('1', '1', [(vector(0), 10)])
    result = named([kai], batch([turn('S0', 50_000, 20, vector(0)), turn('S1', 55_000, 0.6, None)], start=50_000))
    assert result[(50_000, 50_000)]['person_key'] == '1'
    prepared = voices._prepare(batch([turn('S0', 50_000, 20, vector(0)), turn('S1', 55_000, 0.6, None)]), [kai], None)
    assert [t['mixed'] for t in prepared] == [False, True]


def test_an_overlapped_turn_is_mixed_and_never_named():
    """RS1MixedSpeakerTests.testAnOverlappedTurnStaysWithItsOwnVoice: the quarter-overlap rule marks it."""
    ann = profile('1', '1', [(vector(0), 10)])
    turns = [turn('S1', 0, 6, vector(0, toward=1, cosine=0.95)), turn('S2', 6_000, 6, vector(9, toward=10, cosine=0.95)),
             turn('S1', 12_000, 4, vector(0, toward=2, cosine=0.95)), turn('S2', 13_000, 2, vector(9, toward=11, cosine=0.95)),
             turn('S1', 20_000, 6, vector(0, toward=3, cosine=0.95))]
    result = named([ann], batch(turns))
    assert (0, 12_000) not in result, 'the turn S2 talks over half of is not named'
    assert {(0, 0), (0, 20_000)} <= set(result)


def talker_and_singer():
    """RS1MixedSpeakerTests.talkerAndSinger."""
    turns = []
    for index in range(6):
        at = index * 8_000
        turns += [turn('S1', at, 4, vector(0, toward=1 + index, cosine=0.95)), turn('S2', at + 4_000, 4, vector(20 + index))]
    return turns


def talkers_with_alternating_match():
    """One voice alternates between a clear match and a weak match; the other stays consistent (RS1)."""
    turns = []
    for index in range(6):
        at = index * 8_000
        alternating = vector(0, toward=1 + index, cosine=0.9 if index % 2 == 0 else 0.3)
        turns += [turn('S1', at, 4, alternating), turn('S2', at + 4_000, 4, vector(40, toward=41 + index, cosine=0.95))]
    return turns


def samples(turns):
    return [dict(t, vector=t['embedding']) for t in turns]


def test_only_the_unstable_label_is_non_person():
    """RS1MixedSpeakerTests.testOnlyTheUnstableLabelIsNonPerson."""
    assert vq.non_person_turn_labels(samples(talker_and_singer())) == {'S2'}


def test_turns_another_voice_talks_over_do_not_make_their_label_unstable():
    """RS1MixedSpeakerTests.testTurnsAnotherVoiceTalksOverDoNotMakeTheirLabelUnstable."""
    turns = [turn('S1', i * 10_000, 4, vector(0, toward=1 + i, cosine=0.95)) for i in range(3)]
    for index in range(3):
        at = 40_000 + index * 10_000
        turns.append(turn('S1', at, 4, vector(30 + index)))
        turns.append(turn('S2', at + 1_000, 2, vector(5, toward=6 + index, cosine=0.95)))
    assert vq.non_person_turn_labels(samples(turns)) == set()


def test_an_unstable_label_that_matches_a_named_person_is_that_person_not_media():
    """RS1MixedSpeakerTests.testAnUnstableLabelThatMatchesANamedPersonIsThatPersonNotMedia."""
    turns = samples(talkers_with_alternating_match())
    assert vq.non_person_turn_labels(turns) == {'S1'}
    known = vq.KnownVoices([(vector(0), True)], 0.6, 0.05)
    assert vq.non_person_turn_labels(turns, known) == set()
    assert vq.non_person_turn_labels(turns, vq.KnownVoices([(vector(0), False)], 0.6, 0.05)) == {'S1'}
    assert vq.non_person_turn_labels(turns, vq.KnownVoices([(vector(30), True)], 0.6, 0.05)) == {'S1'}
    assert vq.non_person_turn_labels(samples(talker_and_singer()), known) == {'S2'}


def test_new_audio_of_a_named_person_is_matched_not_greyed():
    """RS1MixedSpeakerTests.testNewAudioOfANamedPersonIsMatchedNotGreyed (Nora enrolled at weight 40)."""
    nora = profile('1', '1', [(vector(0), 40)])
    turns = talkers_with_alternating_match()
    prepared = voices._prepare(batch(turns), [nora], None)
    assert not any(t['mixed'] for t in prepared if t['label'] == 'S1'), 'her turns stay clean'
    result = named([nora], batch(turns))
    assert any(n['person_key'] == '1' for n in result.values()), 'and the clear ones are named Nora'


def test_a_singer_beside_a_known_talker_is_never_named():
    """RS1MixedSpeakerTests.testCommitMarksOnlyTheUnstableLabel...: the singer's label is mixed, the talker named.
    MX1: the one singer turn that is exactly a known person's voice on its own is named after them, never the rest."""
    talker = profile('1', '1', [(vector(0), 10)])
    singer_like = profile('2', '2', [(vector(20), 10)])
    result = named([talker, singer_like], batch(talker_and_singer()))
    starts = {start for _, start in result}
    assert starts == {index * 8_000 for index in range(6)} | {4_000}, 'every talker turn, no other singer turn'
    assert result[(0, 4_000)]['person_key'] == '2'


def test_voice_quality_routes_coherent_speech_and_incoherent_singing_differently():
    """VoiceClusterTests.testVoiceQualityRoutesCoherentSpeechAndIncoherentSingingDifferently."""
    coherent = [vq.Sample(3_000, 'speaker', vector(0, toward=i + 1, cosine=0.95)) for i in range(6)]
    sung = [vq.Sample(3_000, 'singer', vector(i)) for i in range(6)]
    assert not vq.non_person_labels(coherent)
    assert vq.non_person_labels(sung)


def test_voice_quality_routes_fragmented_group_audio_but_not_two_person_conversation():
    """VoiceClusterTests.testVoiceQualityRoutesFragmentedGroupAudioButNotTwoPersonConversation."""
    group = [vq.Sample(900, f'voice-{i % 6}', vector(i)) for i in range(12)]
    conversation = [vq.Sample(4_000, f'speaker-{i % 2}', vector(i % 2)) for i in range(12)]
    assert vq.non_person_labels(group)
    assert not vq.non_person_labels(conversation)


# -- PR 353: one label per person in a pass ----------------------------------------------------------------------------
# The phone's tests insert both labels over the same ten seconds directly (no commit). Fresh server turns go through
# commit's quarter-overlap rule, so here the two labels follow each other in the pass instead; the rule is the same.

def seeded():
    """VoiceSuggestionTests.seeded: Nora tagged from `vector(1)`."""
    return profile('1', '1', [(suggestion_vector(1), 10)])


def test_auto_match_refuses_a_new_second_name_in_one_pass(monkeypatch):
    monkeypatch.setattr(voices, 'ONE_LABEL_PER_PASS', True)  # the PR 353 rule, off until it merges
    """VoiceSuggestionTests.testAutoMatchRefusesANewSecondNameInOnePass."""
    result = named([seeded()], batch([turn('S1', 100_000, 10, suggestion_vector(0.95)),
                                      turn('S2', 110_000, 10, suggestion_vector(0.85))]))
    assert set(result) == {(100_000, 100_000)}, 'a new automatic guess cannot give the person a second label'


def test_one_label_per_pass_is_per_pass():
    """Two batches are two passes: the same person is named once in each."""
    first = batch([turn('S1', 100_000, 10, suggestion_vector(0.95))])
    second = batch([turn('S1', 700_000, 10, suggestion_vector(0.85))])
    assert set(named([seeded()], first, second)) == {(100_000, 100_000), (700_000, 700_000)}


def test_the_closer_label_wins_whatever_the_order(monkeypatch):
    monkeypatch.setattr(voices, 'ONE_LABEL_PER_PASS', True)  # the PR 353 rule, off until it merges
    result = named([seeded()], batch([turn('S1', 100_000, 10, suggestion_vector(0.85)),
                                      turn('S2', 110_000, 10, suggestion_vector(0.95))]))
    assert set(result) == {(100_000, 110_000)}


def test_auto_match_does_not_let_a_closer_new_claim_duplicate_an_existing_name(monkeypatch):
    monkeypatch.setattr(voices, 'ONE_LABEL_PER_PASS', True)  # the PR 353 rule, off until it merges
    """VoiceSuggestionTests.testAutoMatchDoesNotLetACloserNewClaimDuplicateAnExistingName (stage 3 input: S1 already
    holds Nora). The stored name keeps its label; the closer new match is refused and S1's stored name is not
    rewritten (it is not in the result: the phone leaves the row as it is)."""
    result = named([seeded()], batch([turn('S1', 100_000, 10, suggestion_vector(0.85), person_key='1', assignment='auto'),
                                      turn('S2', 110_000, 10, suggestion_vector(0.95))]))
    assert (100_000, 110_000) not in result


def test_auto_match_reassigns_a_name_reserved_only_by_a_group_being_cleared():
    """VoiceSuggestionTests.testAutoMatchReassignsANameReservedOnlyByAGroupBeingCleared."""
    result = named([seeded()], batch([turn('S1', 100_000, 10, suggestion_vector(0.1, axis=7), person_key='1',
                                           assignment='auto'),
                                      turn('S2', 110_000, 10, suggestion_vector(0.95))]))
    assert set(result) == {(100_000, 110_000)}


def test_the_owner_joining_two_labels_lifts_the_rule_for_that_person():
    """`ownerJoined`: the owner tagged the person under two labels of the pass, so a third is not refused."""
    voice = suggestion_vector(0.95)
    result = named([seeded()], batch([turn('S1', 100_000, 10, voice, person_key='1', assignment='owner'),
                                      turn('S2', 110_000, 10, voice, person_key='1', assignment='owner'),
                                      turn('S3', 120_000, 10, suggestion_vector(0.9))]))
    assert set(result) == {(100_000, 120_000)}


@pytest.mark.parametrize('rule', [True, False])
def test_the_rule_can_be_switched_off_if_pr_353_does_not_merge(monkeypatch, rule):
    monkeypatch.setattr(voices, 'ONE_LABEL_PER_PASS', rule)
    result = named([seeded()], batch([turn('S1', 100_000, 10, suggestion_vector(0.95)),
                                      turn('S2', 110_000, 10, suggestion_vector(0.85))]))
    assert len(result) == (1 if rule else 2)


# -- MX1: clear turns inside a set-aside voice ------------------------------------------------------------------------

def wearer_inside_tv(wearer_at=(2, 6), seconds=4):
    """`MX1MixedVoiceTurnTests.wearerInsideTV`: a steady S1, and S2 holding eight TV sounds and the wearer's turns."""
    turns, tv = [], 100
    for index in range(10):
        at = index * 10_000
        turns.append(turn('S1', at, 4, vector(40, toward=41 + index, cosine=0.95)))
        if index in wearer_at:
            turns.append(turn('S2', at + 5_000, seconds, vector(0, toward=10 + index, cosine=0.9)))
        else:
            turns.append(turn('S2', at + 5_000, 4, vector(tv)))
            tv += 1
    return turns


def test_the_wearers_own_turns_inside_a_tv_voice_are_named_and_the_tv_is_not():
    """MX1MixedVoiceTurnTests.testTheWearersOwnTurnsInsideATVVoiceAreNamedAndTheTVStaysSetAside."""
    me = profile('1', '1', [(vector(0), 40)])
    result = named([me], batch(wearer_inside_tv()))
    assert {k[1] for k, n in result.items() if n['person_key'] == '1'} == {25_000, 65_000}
    assert all(n['confidence'] >= 0.75 for n in result.values())


def test_short_overlapped_or_unclear_turns_stay_set_aside():
    """MX1MixedVoiceTurnTests.testShortOverlappedOrUnclearTurnsStaySetAside."""
    me = profile('1', '1', [(vector(0), 40)])
    turns = wearer_inside_tv()
    turns[5] = turn('S2', 25_000, 1.5, vector(0, toward=12, cosine=0.9))
    turns.append(turn('S3', 65_500, 3, vector(70)))
    turns.append(turn('S2', 105_000, 4, vector(0, toward=13, cosine=0.7)))
    turns.sort(key=lambda t: t['start_ms'])
    assert not [k for k in named([me], batch(turns))]


def test_a_tv_profile_never_names_a_turn_and_two_people_in_one_voice_name_none():
    """MX1MixedVoiceTurnTests.testANotAPersonProfileNeverNamesATurnAndTwoPeopleInOneVoiceNameNone."""
    assert not named([profile('9', None, [(vector(0), 40)])], batch(wearer_inside_tv()))
    me, nora = profile('1', '1', [(vector(0), 40)]), profile('2', '2', [(vector(1), 40)])
    turns = wearer_inside_tv(wearer_at=(2,))
    turns[13] = turn('S2', 65_000, 4, vector(1, toward=30, cosine=0.9))
    assert not [k for k, n in named([me, nora], batch(turns)).items() if k[1] % 10_000 == 5_000]
