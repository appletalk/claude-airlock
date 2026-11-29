from hypothesis import given, settings, strategies as st


@settings(database=None)
@given(st.lists(st.integers()))
def test_sorting_changes_nothing_on_purpose(xs):
    assert sorted(xs) == xs
