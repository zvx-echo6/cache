import importlib.util, json, pathlib, tempfile, unittest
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
    def test_live_requires_cap_before_transport(self):
        with tempfile.TemporaryDirectory() as d:
            items=pathlib.Path(d)/"i.json";items.write_text("[]");args=type("A",(),{"items":str(items),"mode":"live","cap_usd":None,"input_price":0,"output_price":0,"max_output_tokens":128,"responses":None,"batch_size":50,"out":str(pathlib.Path(d)/"o")})()
            with self.assertRaises(SystemExit):g.run(args)
    def test_cost_guard_blocks_over_budget(self):
        with self.assertRaisesRegex(ValueError,"exceeds cap"):
            g.guard_cost([{"id":"x","target":"long name"}],0.000001,10,100,512)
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
