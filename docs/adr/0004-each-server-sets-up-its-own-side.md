# Each server sets up its own side of a pair

A `sea-nettle` run administers only the server it runs on, signed in as that
server's initial administrator, and does only that server's part of the setup
spec. One run that set up both servers would need both initial administrators'
passwords. That would put the source administrator's password on the replica or
on a workstation, and on the replica a compromise would then also expose the
source's administrator. The peer credentials that `setup` handles are those of
the peer's sync account, whose rights the spec chooses: it reads the password
to sign in, and stores the entry key.

There is one exception. With an administrator as the source's sync account, a
run on the replica also adds the spec users' mappings to the source's entry for
the replica, signed in to the source as that sync account (R-PAIR-9). The source
streams links only by its own user mappings, and a run there cannot write them:
the replica's sync account may be a standard user, who cannot list the replica's
users, and the source cannot tell a Peer Login user from a local user of the
same name. The exception gives the replica no rights it does not already have.

## Considered Options

- Making the replica's sync account an administrator, so that the source's run
  could list the replica's users. A compromised source would then have
  administrator access to the replica, and a local user could still be mapped by
  mistake.

## Consequences

- A fresh pair takes four runs: on the source, the replica, the source, and the
  replica again. Each server's peer entry needs the sync account that the other
  server's run creates, so a run reports as findings what needs a run on the
  other server first.
- With an administrator as the source's sync account, a compromised replica
  still has administrator access to the source. That is the spec's choice;
  `setup` never grants administrator rights to make a spec work (R-PAIR-5).
