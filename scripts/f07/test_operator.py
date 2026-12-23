import unittest
from unittest.mock import Mock

from f07_operator import verify


class IdentityTest(unittest.TestCase):
    def test_live_grant_required_each_time(self):
        account = {"id": 2, "role": "administrator", "status": "active"}
        profile = {"id": 1, "confirmed": True, "accounts": [account]}
        members = {"payload": [{"id": 1}]}
        get = Mock(side_effect=[profile, members, dict(profile, id=2)])
        self.assertTrue(verify(get))
        self.assertFalse(verify(get))
        for change in ({"id": 1}, {"role": "agent"}, {"status": "suspended"}):
            self.assertFalse(verify(Mock(return_value=dict(profile, accounts=[account | change]))))
        self.assertFalse(verify(Mock(return_value=dict(profile, confirmed=False))))
        self.assertFalse(verify(Mock(side_effect=[profile, {"payload": [{"id": 2}]}])))
