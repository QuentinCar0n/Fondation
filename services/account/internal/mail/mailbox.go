package mail

import (
	"strings"
	"sync"
)

// Mailbox keeps the last messages sent to test addresses in memory. It backs the explicit
// test mode (MAIL_TEST_DOMAIN + MAIL_TEST_KEY): nothing is ever sent for those addresses.
type Mailbox struct {
	mu   sync.Mutex
	max  int
	msgs []Message
}

// NewMailbox returns a mailbox that keeps at most max messages.
func NewMailbox(max int) *Mailbox { return &Mailbox{max: max} }

// Put stores a message, dropping the oldest past the limit.
func (b *Mailbox) Put(m Message) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.msgs = append(b.msgs, m)
	if len(b.msgs) > b.max {
		b.msgs = b.msgs[len(b.msgs)-b.max:]
	}
}

// Latest returns the newest message for an address.
func (b *Mailbox) Latest(to string) (Message, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	for i := len(b.msgs) - 1; i >= 0; i-- {
		if strings.EqualFold(b.msgs[i].To, to) {
			return b.msgs[i], true
		}
	}
	return Message{}, false
}
