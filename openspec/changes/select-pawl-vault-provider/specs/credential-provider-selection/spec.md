## Purpose

Give the user a predictable choice of who may offer, fill, or save a website login in a Bark window, including when their chosen vault is unavailable.

## ADDED Requirements

### Requirement: Selected website password provider
Bark SHALL use the selected provider exclusively for built-in website password flows.

#### Scenario: An existing Chromium login matches
- **GIVEN** a regular profile already contains a Chromium login and the user has selected Pawl Vault
- **WHEN** a matching sign-in page loads or the user focuses its login field
- **THEN** only Pawl may offer a saved login or fill credentials through the browser
- **AND** Chromium does not automatically sign in, generate a password, or offer to save or update the submission

#### Scenario: Returning to Chromium
- **WHEN** the user selects Chromium and relaunches Bark
- **THEN** the owning profile can use its existing Chromium logins and Pawl does not offer credentials
- **AND** changing the provider neither copies nor deletes stored credentials

#### Scenario: Chromium save offers were turned off before choosing Pawl
- **GIVEN** a user previously disabled Chromium's save offers and now runs Bark with Pawl selected
- **WHEN** a supported regular-window login succeeds on a site that permits saving
- **THEN** Bark offers the applicable Pawl save or management action
- **AND** the user's Chromium setting retains its previous value

#### Scenario: An administrator disables saving
- **GIVEN** an administrator disables password saving globally or blocks password management for the site
- **WHEN** the user submits a login on that site with Pawl selected
- **THEN** Bark offers no save or update and neither provider stores the submission

#### Scenario: Change the preference during a live credential request
- **WHEN** the user selects a different provider while Bark is running
- **THEN** Settings identifies the running provider and explains that the selection takes effect after a restart
- **AND** the current request remains with the running provider

### Requirement: Provider availability
Bark SHALL preserve the user's provider selection across disconnects, locks and restarts.

#### Scenario: Locked or incompatible provider
- **GIVEN** Pawl is selected
- **WHEN** the provider is locked, closed or refuses the signed Bark client
- **THEN** Bark shows the applicable recovery action in Passwords settings
- **AND** no Chromium suggestion, automatic fill or save substitutes for Pawl
- **AND** after unlocking or reopening Pawl, a new field gesture on the same page can offer accounts and restore supported save and modal passkey actions without a reload or a visit to Settings
- **AND** leaving the field during recovery leaves the former field untouched and its account chooser closed

#### Scenario: Navigate before page attachment
- **GIVEN** a Bark profile with Pawl selected and a Chromium password already stored
- **WHEN** a document appears before Bark attaches its credential UI or while a page is being transferred
- **THEN** Chromium does not deliver a stored password to the document

### Requirement: Bound consent
Bark SHALL honor a Pawl credential selection only for the chosen account in the requesting foreground field, document, profile and native owner. The one exception is the rest of the same sign-in: after Bark fills a username, password or one-time code from an account the user picked, a genuine gesture on a field of a kind not yet filled from that pick, in the same tab, origin and profile, fills once from that account without a second chooser; the attempt spends that kind even if Pawl then denies authorization. A password fill also fills its form's username.

#### Scenario: Account chooser outlives the field
- **GIVEN** passwords or one-time codes exist for an embedded sign-in form
- **WHEN** the user opens the chooser and switches space, pane or profile before Pawl replies
- **THEN** the result is discarded and neither page receives a secret

#### Scenario: Pawl authorization temporarily takes focus
- **GIVEN** the user chose a password or one-time code for the selected field
- **WHEN** Pawl asks for device-owner authorization and the user approves it
- **THEN** Bark fills the original selected field once its window and field have focus again, without asking the user to select the account a second time

#### Scenario: User leaves the original page during Pawl authorization
- **GIVEN** the user chose a password or one-time code and Pawl is authorizing the request
- **WHEN** the user dismisses authorization, switches the selected Bark tab, pane, profile or window, or changes the focused field
- **THEN** the original choice expires and no subsequent field receives the secret
- **AND** if an unrelated application has focus when Pawl replies, Bark leaves that application in the foreground

#### Scenario: Sign-in asks for the username, password and code on separate steps
- **GIVEN** the user picked an account at a username field whose form shows no password field, and Bark filled only the username without fetching a secret
- **WHEN** the user clicks or tabs into the password field and later a one-time code field in the same tab, origin and profile, on the same document or a later one
- **THEN** Bark fills the password and then the code of the picked account without showing the chooser
- **AND** a pick at a username field whose form shows a password field fills both, as a pick at the password field does
- **AND** the same holds for a password field after a picked one-time code

#### Scenario: A picked account is not reused outside its sign-in
- **GIVEN** the user picked an account and Bark filled a field from it
- **WHEN** the next field is of a kind already filled from that pick, belongs to another origin, profile or tab, or follows a visit to another origin
- **THEN** Bark shows the chooser and fills nothing until the user selects an account
- **AND** a pick the user replaced with another account is forgotten

#### Scenario: A login changes while the vault is authorizing a fill
- **GIVEN** the user picked an account for a password field
- **WHEN** Pawl returns a different username for that entry
- **THEN** the field stays untouched
- **AND** the user can reopen the chooser and approve the updated account

#### Scenario: The site accepts both personal and work passkeys
- **GIVEN** both accounts can sign in to the same site and the user chooses the personal account
- **WHEN** Pawl returns an assertion for the work credential
- **THEN** Bark cancels the request and the site receives no assertion

#### Scenario: Script focuses the login field
- **WHEN** a page puts focus on a password field without user interaction
- **THEN** it cannot open Pawl's picker or request a secret
- **AND** a supported mouse or keyboard gesture on that field can open the picker

### Requirement: Consented credential writes
Bark SHALL offer an explicit, correctly targeted save or update for a validated regular-window website login.

#### Scenario: Update a known login after redirect
- **WHEN** the user approves updating a uniquely matched login after a successful submission and redirect
- **THEN** Pawl saves the new password on the approved entry for the original site
- **AND** the original profile owns the offer and Chromium stores no copy

#### Scenario: Several entries could be overwritten
- **WHEN** matching the login yields multiple possible update targets or the selected entry changes before saving
- **THEN** an unselected or changed entry cannot be silently overwritten

#### Scenario: The connected vault only supports manual management
- **GIVEN** the selected vault cannot condition a write on the state of an entry
- **WHEN** a user submits a login for a new or existing account
- **THEN** Bark offers to open Pawl so the user can manage the login there
- **AND** accepting the offer shares neither the submitted password nor the site with the launcher

#### Scenario: The vault reply is lost after consent
- **WHEN** Bark sends an approved write and loses the reply while the submission is still current
- **THEN** Bark tells the user to check the entry in Pawl
- **AND** it sends no further write for that submission

#### Scenario: Site used in a private window
- **WHEN** a successful private-window login is submitted
- **THEN** Bark offers no credential write from that submission and records no persistent browser-side login history for the integration

### Requirement: Authenticator choice
Selecting Pawl SHALL preserve Chromium's site and relying-party checks and the user's ability to choose a supported external security key.

#### Scenario: Supported modal passkey sign-in
- **WHEN** a site requests a supported passkey and the user chooses Pawl
- **THEN** the resulting signature belongs to that request and can be verified by the relying party
- **AND** cancelling consent settles only that request

### Requirement: Recognizable credential management
Bark SHALL identify the selected provider at its password-management entry points.

#### Scenario: Open Passwords from a profile
- **WHEN** the user opens password management with Pawl selected
- **THEN** they reach Pawl management or connection settings for Bark
- **AND** an unavailable provider has a visible status

#### Scenario: Open the built-in password manager directly
- **GIVEN** Pawl is the running provider
- **WHEN** the user invokes a browser password-management shortcut, built-in URL or context menu
- **THEN** the browser routes management to Pawl or its connection settings
- **AND** the page cannot receive credentials from Chromium through that action

#### Scenario: A password-management page returns from history
- **GIVEN** a regular window restores a password-management page while Pawl is selected
- **WHEN** the user brings that page to the foreground and chooses Open Password Settings
- **THEN** Bark opens its Privacy settings
- **AND** restoring the page in a background tab leaves the foreground window and its focus unchanged
