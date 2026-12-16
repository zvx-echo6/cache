import importlib.util, json, pathlib, tempfile, unittest
from unittest.mock import patch
spec=importlib.util.spec_from_file_location("generate",pathlib.Path(__file__).with_name("generate.py"));g=importlib.util.module_from_spec(spec);spec.loader.exec_module(g)
class GenerateTest(unittest.TestCase):
    def test_strict_ids_phones_and_abstain(self):
        good={"items":[{"id":"a","decision":"read","ipa":"boʊˈiːzi","context_dependent":False},{"id":"b","decision":"uncertain","ipa":None,"context_dependent":False}]}
        self.assertEqual(len(g.validate(good,["a","b"])),2)
        for ids,reply in [(["a"],{"items":[]}),(["a"],{"items":[dict(good["items"][0],id="foreign")]}),(["a"],{"items":[dict(good["items"][0],ipa="<s>")]})]:
            with self.assertRaises(ValueError):g.validate(reply,ids)
    def test_batch_contexts_once_and_limit(self):
        rows=[{"id":str(i),"admin":["US","Idaho"]} for i in range(51)];b=list(g.batches(rows));self.assertEqual([len(x["items"]) for x in b],[50,1]);self.assertEqual(b[0]["contexts"],["US","Idaho"])
        with self.assertRaises(ValueError):list(g.batches(rows,51))
    def test_phone_checks_match_the_device(self):
        for ipa in ("kˌɔːɹ dəlˈeɪn", "ɚʷ", "ɚ" * 128):
            with self.subTest(ipa=ipa):
                self.assertTrue(g.valid_ipa(ipa))
        for ipa in ("ˈ", "a ˈ", " a", "a  b", "a\n", "aɷ", "a_",
                    "ɚ" * 129, "a\ud800"):
            with self.subTest(ipa=ipa):
                reply = {"items":[{"id":"a","decision":"read","ipa":ipa,"context_dependent":False}]}
                with self.assertRaisesRegex(ValueError, "invalid phone string"):
                    g.validate(reply, ["a"])
    def test_live_requires_cap_before_transport(self):
        with tempfile.TemporaryDirectory() as d:
            items=pathlib.Path(d)/"i.json";items.write_text("[]");args=type("A",(),{"items":str(items),"mode":"live","cap_usd":None,"input_price":0,"output_price":0,"max_output_tokens":128,"responses":None,"batch_size":50,"out":str(pathlib.Path(d)/"o")})()
            with self.assertRaises(SystemExit):g.run(args)
    def test_cost_guard_blocks_over_budget(self):
        with self.assertRaisesRegex(ValueError,"exceeds cap"):
            g.guard_cost([{"id":"x","target":"long name"}],0.000001,10,100,512)
    def test_live_requires_both_positive_finite_prices(self):
        with tempfile.TemporaryDirectory() as d:
            items = pathlib.Path(d) / "items.json"
            items.write_text('[{"id":"x"}]')
            cli = ["generate.py", "--mode", "live", "--items", str(items),
                   "--out", str(pathlib.Path(d) / "out"), "--cap-usd", "1"]
            for flag, other in (("--input-price", "--output-price"),
                                ("--output-price", "--input-price")):
                for price in (None, "0", "-1", "nan", "inf"):
                    with self.subTest(flag=flag, price=price):
                        args = cli + [other, "1"]
                        if price is not None:
                            args.extend([flag, price])
                        with patch.object(g.sys, "argv", args):
                            with self.assertRaisesRegex(SystemExit, f"{flag} must be a positive"):
                                g.main()
            with patch.object(g.sys, "argv", cli + ["--input-price", "1", "--output-price", "1"]):
                with self.assertRaisesRegex(SystemExit, "live transport is intentionally not implemented"):
                    g.main()
    def test_cost_guard_estimates_a_positive_cost(self):
        self.assertGreater(g.guard_cost([{"id":"x"}], 1, 1, 1), 0)
    def test_replay_writes_strict_request_and_zero_spend_ledger(self):
        with tempfile.TemporaryDirectory() as d:
            items=pathlib.Path(d)/"items.json";items.write_text('[{"id":"boise-1","target":"Boise","unit":"word","admin":["US","Idaho"]}]')
            replies=pathlib.Path(d)/"responses.json";replies.write_text('[{"items":[{"id":"boise-1","decision":"read","ipa":"bˈɔɪzi","context_dependent":false}]}]')
            out=pathlib.Path(d)/"ledger.json";args=type("A",(),{"items":str(items),"mode":"replay","cap_usd":None,"responses":str(replies),"batch_size":50,"out":str(out),"requests_out":None})()
            self.assertEqual(g.run(args),0)
            request=json.loads(pathlib.Path(str(out)+".requests.json").read_text())[0]
            self.assertEqual(request["contexts"],["US","Idaho"]);self.assertFalse(request["response_schema"]["additionalProperties"])
            ledger=json.loads(out.read_text());self.assertEqual(ledger["usage"]["cost_usd"],0);self.assertEqual(len(ledger["decisions"]),1)
if __name__=="__main__":unittest.main()
