# Harness iOS environment

This is the Harness adaptation, not the runtime specification of Fish Pocket. Read references/capabilities.md through skill_resource before relying on a host feature.

On-device tools read and change files only inside HarnessWorkspace. Paths are relative, traversal and symbolic-link escapes are rejected. File picker imports are copies. Exports are explicit shares. The native app has no process launcher, embedded Python/Node, local git CLI, package manager or compiler.

When a runtime is connected, bash, python and node execute on that separate computer/server. Call runtime_info before relying on installed software. The supplied server is a Python standard-library HTTP service; it launches actual host interpreters with bounded deadlines and output. Availability of bash, Python, Node, pip, git or a compiler depends on that host. Loading this skill cannot install them.

Native workspace and host workspace are separate. Use runtime_push_file to send a complete native text file before executing it. Use runtime_pull_file to retrieve a complete text file before native export or github_commit. Transfers use the same relative path on both sides and are limited to 24000 characters. They overwrite explicitly, reject truncated remote data, and are subject to Ask mode approval. For larger/binary assets use a user-managed host workflow; do not pretend the text bridge transferred them.

Commands can change host files and use the network with the runtime account's permissions. Workspace path validation is not a process sandbox: arbitrary code can access everything that account can. Run the server under a dedicated account/container on a trusted host; the model must stay within the user's authorized task. The app does not send its GitHub PAT to this executor.

Check stdout, stderr, exit_code, timed_out and truncated. Treat errors as data, investigate and fix before claiming completion. After Stop or a network disconnect an accepted command may continue until its server deadline; check the result/files before retrying side effects.

The app can be suspended by iOS when backgrounded or locked. There are no persistent daemons or scheduled model runs on the phone. Do not promise access to Contacts, Calendar, Photos libraries, device control, Pocket browser tools or iCTRL unless the current tool catalog actually provides them.
