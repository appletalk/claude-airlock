from hypothesis import given, settings, strategies as st


@settings(database=None)
@given(st.lists(st.integers()))
def test_reversing_twice_is_identity(xs):
    assert list(reversed(list(reversed(xs)))) == xs
