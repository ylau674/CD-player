import AudioCheck

@main
struct AudioCheckCommand {
    @MainActor
    static func main() async {
        await AudioCheck.main()
    }
}
