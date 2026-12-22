package management

// Sentences used by more than one handler. Everything here is shown to people as it is, so
// it says what happened and what to do, and the technical cause goes to the log instead.
const (
	invalidBodyMessage         = "The request could not be read. Check the values and try again."
	notReadyMessage            = "VibeRouter is still starting. Try again in a moment."
	saveFailedMessage          = "The change could not be saved. Check that this disk has free space and try again."
	accountNotFoundMessage     = "That account was not found. Refresh the list and try again."
	accountMissingMessage      = "Choose an account first."
	accountsUnreadableMessage  = "The saved accounts could not be read. Check that VibeRouter can open its accounts folder."
	logsUnreadableMessage      = "The log files could not be read. Check that VibeRouter can open its logs folder."
	logNotFoundMessage         = "That log file was not found. Refresh the list and try again."
	latestVersionMessage       = "Could not check for a new version. Check your internet connection and try again."
	noModelSettingsMessage     = "There are no saved model settings for that provider."
	removeFailedMessage        = "The account could not be removed. Check that VibeRouter can change its accounts folder."
	providerUnreachableMessage = "The provider could not be reached. Check your internet connection and try again."
)
