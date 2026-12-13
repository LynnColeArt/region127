import concurrent.futures
import json
import time
from support import Case


class StepFunctions(Case):
    service = "sfn"

    def machine(self, states, name="sample"):
        return self.call("CreateStateMachine", name=name, description="example",
                         definition=json.dumps(dict(StartAt=next(iter(states)), States=states)))["stateMachineArn"]

    def run_machine(self, arn, data, name="example"):
        started = self.call("StartExecution", stateMachineArn=arn, input=json.dumps(data), name=name)
        self.assertEqual(started["executionArn"], f"arn:aws:states:us-east-1:000000000000:execution:{arn}:{name}")
        result = self.call("DescribeExecution", executionArn=started["executionArn"])
        self.assertEqual(result["startDate"], started["startDate"])
        self.assertEqual(result["stateMachineArn"], arn)
        self.assertEqual(json.loads(result["input"]), data)
        return result

    def test_lifecycle(self):
        self.fault("CreateStateMachine", "InvalidDefinition", name="bad", definition="not JSON")
        arn = self.machine({"ok": {"Type": "Succeed"}})
        self.assertEqual(arn, "arn:aws:states:us-east-1:000000000000:stateMachine:sample")
        self.fault("CreateStateMachine", "ConflictException", name="sample", definition="{}")
        desc = self.call("DescribeStateMachine", stateMachineArn=arn)
        self.assertEqual(desc["definition"]["StartAt"], "ok")
        self.assertEqual(desc["description"], "example")
        self.assertEqual(self.call("ListStateMachines"), dict(nextToken="", stateMachines=[
            dict(stateMachineArn=arn, name="sample", creationDate=desc["creationDate"])]))
        ex = self.run_machine(arn, {"hello": True})
        self.assertEqual(ex["status"], "SUCCEEDED")
        self.assertEqual(json.loads(ex["output"]), {"hello": True})
        self.assertEqual(self.call("ListExecutions", stateMachineArn=arn)["executions"],
                         [{k: v for k, v in ex.items() if k not in {"input", "output"}}])
        self.assertFalse(self.call("ListExecutions", stateMachineArn="other")["executions"])
        self.assertIn("stopDate", self.call("StopExecution", executionArn=ex["executionArn"], cause="cancel"))
        self.assertEqual(self.call("DescribeExecution", executionArn=ex["executionArn"])["status"], "ABORTED")
        self.call("DeleteStateMachine", stateMachineArn=arn)
        self.assertFalse(self.call("ListStateMachines")["stateMachines"])
        self.fault("StartExecution", "ExecutionDoesNotExist", stateMachineArn=arn)
        self.fault("DescribeExecution", "ExecutionDoesNotExist", executionArn="no")

    def test_branching(self):
        arn = self.machine({
            "choice": {"Type": "Choice", "Choices": [
                {"Variable": "$.n", "GreaterThan": 3, "Next": "task"},
                {"Variable": "$.n", "Equals": 0, "Next": "done"},
                {"Variable": "$.n", "LessThan": 0, "Next": "done"}], "Default": "fail"},
            "task": {"Type": "Task", "Next": "map"},
            "map": {"Type": "Map", "Next": "fork"},
            "fork": {"Type": "Parallel", "Next": "done"},
            "done": {"Type": "Succeed"},
            "fail": {"Type": "Fail", "Error": "Oops", "Cause": "not allowed"}})
        for n in (5, 0, -1):
            self.assertEqual(self.run_machine(arn, dict(n=n), str(n))["status"], "SUCCEEDED")
        result = self.run_machine(arn, dict(n=2))
        self.assertEqual(result["status"], "FAILED")
        self.assertEqual(json.loads(result["output"]), {"Error": "Oops", "Cause": "not allowed"})

    def test_go_definition_defaults_and_choice_operators(self):
        empty = self.call("CreateStateMachine", name="empty", definition='{"Comment":"example"}')
        self.assertEqual(self.call("DescribeStateMachine", stateMachineArn=empty["stateMachineArn"])["definition"],
                         {"States": None, "Comment": "example"})
        original = {
            "choose": dict(Type="Choice", Choices=[
                dict(Variable="$.n", IsNumeric=True, Next="fail"),
                dict(Variable="$.n", NumericEquals=1, Next="fail"),
                dict(Variable="$.n", IsString=False, Next="fail"),
                dict(Variable="$.n", Equals=1, Next="task")], Default="fail"),
            "task": dict(Type="Task", Parameters={}, Retry=[{}], Catch=[{}], Next="done"),
            "done": dict(Type="Succeed", End=False),
            "fail": dict(Type="Fail", Error="wrong branch")}
        arn = self.machine(original)
        states = self.call("DescribeStateMachine", stateMachineArn=arn)["definition"]["States"]
        self.assertEqual(states["task"]["Retry"], [{"ErrorEquals": None}])
        self.assertEqual(states["task"]["Catch"], [{"ErrorEquals": None, "Next": ""}])
        self.assertNotIn("Parameters", states["task"])
        self.assertEqual(states["done"], {"Type": "Succeed"})
        self.assertEqual(states["choose"]["Choices"][1], {"Variable": "$.n", "Next": "fail"})
        self.assertEqual(self.run_machine(arn, {"n": 1})["status"], "SUCCEEDED")

    def test_go_pass_state(self):
        arn = self.machine({"pass": dict(Type="Pass", Result={"updated": True}, End=True)})
        result = self.run_machine(arn, {"original": True})
        self.assertEqual(json.loads(result["output"]), {"original": True})
        arn = self.machine({"pass": dict(Type="Pass", Next="done"), "done": dict(Type="Succeed")}, "loop")
        self.assertEqual(self.run_machine(arn, {}, "loop")["output"], "execution step limit exhausted")

    def test_wait_and_step_limit(self):
        arn = self.machine({"delay": dict(Type="Wait", Seconds=.35, Next="done"), "done": {"Type": "Succeed"}})
        start = time.monotonic()
        with concurrent.futures.ThreadPoolExecutor(1) as pool:
            running = pool.submit(self.run_machine, arn, {})
            time.sleep(.05)
            self.request("PUT", "/during-wait")
            self.assertFalse(running.done(), "wait should not block S3 access")
            self.assertEqual(running.result()["status"], "SUCCEEDED")
        self.assertGreaterEqual(time.monotonic() - start, .32)
        loop = self.machine({"loop": dict(Type="Task", Next="loop")}, "bounded")
        result = self.run_machine(loop, {}, "bounded")
        self.assertEqual(result["status"], "FAILED")
        self.assertEqual(result["output"], "execution step limit exhausted")
        self.assertIsNone(result["endDate"])
