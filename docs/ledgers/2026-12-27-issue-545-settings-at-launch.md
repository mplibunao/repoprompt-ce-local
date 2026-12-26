# Settings at launch under a busy lock

| Item | Outcome | Commit |
| --- | --- | --- |
| Read the settings file when another writer holds the lock at launch | Done | `fix(settings): load saved settings when the startup lock is busy` |

I reproduced #545 in a settings test on build 80's source. I saved Show
Tooltips as off and opened a second store with the lock held. It read the
default of on. I still couldn't save after the other writer released the lock.

I limited the wait to about two seconds at startup. The store can read
a complete file while the writer holds the lock because saves replace it
atomically. I kept the byte comparison on the next save. If another writer
finishes a change after the read, the app leaves that change on disk.

I checked the saved value and the next edit with two stores on a temporary
file. I also held the lock when startup needed to create, back up, repair
or migrate the file and checked that nothing was written. Reloading in
place stays in #545.
