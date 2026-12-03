# V2 deployment and acceptance tests

Do not deploy frontend before SQL migration. Apply migration only to a disposable development database first. Workers and attendance become inaccessible to API roles until HR-specific policies are agreed; inventory membership remains private. Existing V1 RPC remains available for compatibility, so V1 clients do not receive idempotency. Existing movement rows have unknown actor (NULL). V2 retries reuse a request ID while the same form stays open; reopening or reloading creates a new request.

Test using a disposable database and authenticated inventory member:
1. Anonymous and non-member: reject movement RPC and warehouse reads.
2. Member: create test item, receive 100, issue 30, verify balance 70.
3. Repeat same request UUID and payload: same movement ID, balance remains 70.
4. Reuse UUID with different quantity: reject.
5. Issue 71: reject; balance remains 70.
6. Simultaneous issues of 50 each: only one succeeds.
7. Verify created_by equals authenticated user ID.
8. Verify workers and attendance inaccessible to API roles until HR policies approved.
9. Test login, logout, language switching, exports and service worker refresh in browser.
10. Verify old client RPC still works; retire after all clients upgrade.
11. Review leaked password protection availability and enable if supported.
No live tests performed by this commit.
