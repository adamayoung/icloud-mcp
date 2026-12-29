/// Every operation the Swift side can answer. Add one when the module behind it works, for example
/// `Operation("mail.tidy") { (input: TextInput) in ... }`. One that isn't here is reported as
/// unsupported, not as a difference.
let operations: [Operation] =
    calendarOperations
    + contactsOperations
    + mailTextOperations
